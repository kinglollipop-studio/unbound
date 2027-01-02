import UIKit
import XCTest

@MainActor
final class DirectOpenCodeTests: XCTestCase {
    let app = XCUIApplication()

    private var layoutWindow: XCUIElement {
        // On the unfolded Duo, the app root can still report portrait while the
        // live window and its controls already use landscape coordinates.
        ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" ? app.windows.firstMatch : app
    }

    private func capture(_ name: String) {
        // The unfolded Duo lives on the inner display; the main screen can be the folded one.
        let screenshot = ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1"
            ? layoutWindow.screenshot() : XCUIScreen.main.screenshot()
        let item = XCTAttachment(screenshot:screenshot)
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }

    private var reviewingSettingsOnPad: Bool {
        ProcessInfo.processInfo.environment["OC_TEST_SETTINGS_REVIEW"] == "1"
            && UIDevice.current.userInterfaceIdiom == .pad
    }

    private func requireSettingsKeyboardAway() throws {
        guard reviewingSettingsOnPad else { return }
        guard app.keyboards.firstMatch.waitForNonExistence(timeout: 5) else {
            capture("settings-keyboard-before-gesture")
            XCTFail("Stop: the iPad keyboard is visible before a Settings drag or long press.")
            throw Failure.missing
        }
    }

    private func requireSettingsPortrait(_ phase: String) throws {
        let currentApp = app
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let size = currentApp.frame.size
            return size.width > 0 && size.height > size.width
        }, object: nil)
        guard XCTWaiter.wait(for: [portrait], timeout: 8) == .completed else {
            capture("settings-portrait-not-confirmed")
            XCTFail("Settings was not in portrait \(phase).")
            throw Failure.missing
        }
    }

    private func waitForControl(_ target: XCUIElement, named name: String, timeout: TimeInterval = 10,
                                scroll: (() -> Void)? = nil, requireVisibleFrame: Bool = false) throws {
        guard target.waitForExistence(timeout: timeout) else {
            capture("missing-" + name)
            XCTFail("Missing visible control \(name)")
            throw Failure.missing
        }
        let window = requireVisibleFrame ? layoutWindow.frame : nil
        let ready = NSPredicate { _, _ in
            guard target.isHittable else { return false }
            guard let window else { return true }
            let frame = target.frame
            return !frame.isEmpty && window.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        if !ready.evaluate(with: target) {
            if let scroll {
                try requireSettingsKeyboardAway()
                scroll()
            } else {
                // Short landscape windows show less than half a portrait page.
                // Scroll far enough to reach the last row in Settings on either.
                let maxDrags = app.frame.height < 500 ? 8 : 4
                for _ in 0..<maxDrags where !ready.evaluate(with: target) {
                    let x: CGFloat = hasWideSidebar && name.hasPrefix("tasks.") ? 0.86 : (app.frame.width > 700 ? 0.60 : 0.50)
                    let up = target.frame.midY > app.frame.midY
                    let from = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: up ? 0.74 : 0.38))
                    let to = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: up ? 0.38 : 0.74))
                    try requireSettingsKeyboardAway()
                    from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
                }
            }
            let hittable = XCTNSPredicateExpectation(predicate: ready, object: target)
            guard XCTWaiter.wait(for: [hittable], timeout: 4) == .completed else {
                capture("offscreen-" + name)
                XCTFail("Couldn’t tap \(name)")
                throw Failure.missing
            }
        }
    }

    private func tap(_ id: String, timeout: TimeInterval = 10) throws {
        let target = app.descendants(matching: .any)[id].firstMatch
        try waitForControl(target, named: id, timeout: timeout)
        target.tap()
    }

    /// The Tasks toolbar button opens/closes Tasks on each device.
    private func openTasks() throws {
        let close = app.buttons["tasks.chat.close"].firstMatch
        if !close.exists {
            let dock = app.buttons["dock.tasks"].firstMatch
            try waitForVisibleFrame(dock, named: "dock-tasks-button", timeout: 10)
            // XCTest reports a missing hit point on this visible tab; tap its center directly.
            dock.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        try waitForVisibleFrame(close, named: "tasks-heading")
    }

    /// The phone Tasks overlay reports its buttons unhittable to XCTest even when they are on screen.
    private func tapTasksClose() throws {
        let close = app.buttons["tasks.chat.close"].firstMatch
        try waitForVisibleFrame(close, named: "tasks.chat.close", timeout: 10)
        close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func closeTasks() throws {
        try tapVisibleButton("tasks.chat.close")
        XCTAssertTrue(app.buttons["tasks.chat.close"].firstMatch.waitForNonExistence(timeout: 8),
                      "Tapping Close tasks should dismiss the board.")
    }

    private func waitForVisibleFrame(_ target: XCUIElement, named name: String, timeout: TimeInterval = 10) throws {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard target.exists else { return false }
            let frame = target.frame
            return !frame.isEmpty && self.layoutWindow.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }, object: target)
        guard XCTWaiter.wait(for: [visible], timeout: timeout) == .completed else {
            capture("offscreen-" + name)
            XCTFail("Missing visible frame for \(name)")
            throw Failure.missing
        }
    }

    private func tapVisibleButton(_ id: String, timeout: TimeInterval = 10) throws {
        let button = app.buttons[id].firstMatch
        try waitForVisibleFrame(button, named: id, timeout: timeout)
        guard button.isEnabled, layoutWindow.frame.contains(button.frame) else {
            capture("offscreen-" + id)
            XCTFail("Couldn’t tap the visible \(id) button.")
            throw Failure.missing
        }
        // XCTest can report a missing hit point on a visible compact toolbar button.
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func revealSettingsButton(_ id: String, aboveSearch: Bool = false) throws -> XCUIElement {
        let button = app.buttons[id].firstMatch
        try revealSettingsControl(button, named: id, aboveSearch: aboveSearch)
        return button
    }

    /// Connections takes the right side of a wide window, so a drag in the middle would scroll the chat.
    private var scrollX: CGFloat {
        let search = app.descendants(matching: .any)["plugins.search"].firstMatch
        let window = app.frame
        guard search.exists, search.frame.width > 0, window.width > 0 else { return 0.5 }
        return min(0.9, max(0.1, (search.frame.midX - window.minX) / window.width))
    }

    private func revealSettingsControl(_ control: XCUIElement, named id: String, aboveSearch: Bool = false, maxDrags: Int = 6) throws {
        let search = app.descendants(matching: .any)["plugins.search"].firstMatch
        try waitForControl(control, named: id)
        let frame = app.frame
        // In a floating iPad sheet, a partly visible row behind the translucent
        // navigation bar can be hittable even though its center hits the bar.
        let navigation = app.navigationBars["Settings"].firstMatch
        let top = !aboveSearch && navigation.exists
            ? navigation.frame.maxY + 6
            : frame.minY + (aboveSearch ? 116 : 65)
        for _ in 0 ..< maxDrags {
            let safeBottom = aboveSearch && search.exists ? search.frame.minY - 6 : frame.maxY - 24
            let center = control.frame.midY
            if control.isEnabled && center > top && center < safeBottom && control.isHittable {
                return
            }
            let start = frame.minY + frame.height * (center > top ? 0.66 : 0.42)
            let distance = min(frame.height * 0.24, max(52, abs(center - (top + safeBottom) / 2)))
            let end = start + (center > top ? -distance : distance)
            func point(_ y: CGFloat) -> XCUICoordinate {
                let review = ProcessInfo.processInfo.environment["OC_TEST_SETTINGS_REVIEW"] == "1"
                let x = review ? min(0.9, max(0.1, (control.frame.midX - frame.minX) / frame.width)) : scrollX
                return app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: (y - frame.minY) / frame.height))
            }
            try requireSettingsKeyboardAway()
            point(start).press(forDuration: 0.05, thenDragTo: point(end), withVelocity: .slow, thenHoldForDuration: 0.4)
        }
        capture("obscured-" + id)
        XCTFail("Could not reveal the center of " + id)
        throw Failure.missing
    }

    private func launchAndPair(_ key: String, screenshot: String? = nil, arguments: [String] = [],
                               verifyDisplayedAddress: Bool = false, pasteLink: Bool = false,
                               showsFirstDay: Bool = false, pauseTutorial: Bool = false, justIssuedLink: String? = nil,
                               secureFixture: Bool = false) throws {
        let link = try XCTUnwrap(justIssuedLink ?? ProcessInfo.processInfo.environment[key],
                                 "Run apple/Tests/StockOpenCode/run-ui.py with the required stock fixture.")
        let address = try XCTUnwrap(URLComponents(string: link), "Invalid isolated fixture link.")
        let schemes = secureFixture ? ["http", "https"] : ["http"]
        guard schemes.contains(address.scheme ?? ""), address.host == "127.0.0.1", address.port != nil,
              address.user == nil, address.password == nil,
              address.path.hasPrefix("/auth/connect/"), address.query == nil, address.fragment == nil else {
            XCTFail("Expected an isolated OpenCode loopback pairing link.")
            throw Failure.missing
        }
        // Apply only on the first launch of a test. The relaunch assertion uses persisted app settings.
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()"] + arguments
        if !showsFirstDay { app.launchArguments += ["-unbound.setupChecklist.profile", "finished"] }
        app.launch()
        if ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" { try requireUnfoldedDuo() }
        if pauseTutorial, app.buttons["learn.later"].firstMatch.waitForExistence(timeout: 4) {
            try tap("learn.later")
        }
        if reviewingSettingsOnPad {
            try requireSettingsPortrait("before pairing")
            print("Verified the disposable iPad is in portrait before pairing.")
        }
        let field = app.secureTextFields["server.link"].firstMatch
        // At the largest text size XCTest can report this secure field hittable while it is still below the fold.
        try waitForControl(field, named: "server.link", timeout: 15, requireVisibleFrame: true)
        if let screenshot { capture(screenshot) }
        if pasteLink {
            if reviewingSettingsOnPad {
                try DirectFixturePaste.fill(link, in: field, app: app) { try self.requireSettingsKeyboardAway() }
            } else {
                try DirectFixturePaste.fill(link, in: field, app: app)
            }
            try tap("server.confirm")
        } else if verifyDisplayedAddress {
            field.tap()
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
            field.typeText(link)
            let entered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (field.value as? String)?.count == link.count
            }, object: nil)
            guard XCTWaiter.wait(for: [entered], timeout: 8) == .completed else {
                XCTFail("The complete link did not arrive in the secure field.")
                throw Failure.missing
            }
            field.typeText("\n")
        } else {
            field.tap()
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
            field.typeText(link + "\n")
        }
        let confirm = app.buttons["server.confirm"].firstMatch
        let pairing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pair with OpenCode"),
                                                object: confirm)
        XCTAssertEqual(XCTWaiter.wait(for: [pairing], timeout: 8), .completed)
        if verifyDisplayedAddress || pasteLink {
            let reviewAddress = app.staticTexts["server.review-address"].firstMatch
            guard reviewAddress.waitForExistence(timeout: 8),
                  let reviewed = URLComponents(string: reviewAddress.label),
                  reviewed.scheme == address.scheme, reviewed.host == address.host, reviewed.port == address.port else {
                XCTFail("The pairing review did not show the exact fixture endpoint.")
                throw Failure.missing
            }
            print("Verified complete secure pairing input and exact displayed loopback endpoint.")
        }
        if justIssuedLink != nil {
            try tapVisibleButton("server.confirm")
        } else {
            try tap("server.confirm")
        }
    }

    enum Failure: Error { case missing }

    func testSimulatorTrialLaunchesApp() throws {
        try simulatorTrial(unfolded: false)
    }

    func testSimulatorTrialLaunchesUnfoldedDuo() throws {
        try simulatorTrial(unfolded: true)
    }

    func testOpenArtifactKeepsItsDraftAndPageThroughBothHingeMoves() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_ARTIFACT_HINGE"] != nil, "Use the isolated Duo hinge fixture.")
        let control = try XCTUnwrap(environment["OC_TEST_ARTIFACT_HINGE"].flatMap(URL.init(string:)))
        guard control.scheme == "http", control.host == "127.0.0.1", control.port != nil else { throw Failure.missing }
        let artifact = try XCTUnwrap(environment["OC_TEST_FOLD_ARTIFACT"])
        let project = try XCTUnwrap(environment["OC_TEST_FOLD_PROJECT"])
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeRight
        defer { XCUIDevice.shared.orientation = .portrait }
        let cardID = try await pairAndShowDuoArtifactCard(control, project: project, artifact: artifact)
        try tapVisibleButton(cardID, timeout: 24)
        print("Duo fixture opened its artifact.")

        let reader = app.descendants(matching: .any)["artifacts.detail"].firstMatch
        let web = reader.webViews.firstMatch
        let save = web.buttons["Save a page edit"].firstMatch
        let live = web.staticTexts["Original page still running"].firstMatch
        let draft = app.descendants(matching: .any)["artifacts.comments.text"].firstMatch
        let divider = app.descendants(matching: .any)["artifact.divider"].firstMatch
        var words = "This comment was not sent."

        try waitForVisibleFrame(web.staticTexts["Page storage ready"].firstMatch, named: "verified artifact", timeout: 18)
        try waitForVisibleFrame(save, named: "artifact save action")
        XCTAssertTrue(divider.exists, "The original reader must be beside the workspace.")
        save.tap()
        try waitForVisibleFrame(web.staticTexts["Saved edit verified"].firstMatch, named: "saved page edit")
        try waitForVisibleFrame(live, named: "ephemeral page state")
        try tapVisibleButton("artifacts.detail.comment")
        let target = web.staticTexts["A paragraph for a comment."].firstMatch
        try waitForVisibleFrame(target, named: "comment target")
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try waitForControl(draft, named: "unsent comment editor")
        draft.tap()
        draft.typeText(words)
        XCTAssertEqual(draft.value as? String, words)

        func moveHinge(_ move: String, beside: Bool) async throws {
            let (_, response) = try await URLSession.shared.data(from: control.appending(path: move))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            if beside {
                try requireUnfoldedDuo()
            } else {
                try await requireFoldedDuo()
            }
            let changed = beside ? divider.waitForExistence(timeout: 8) : divider.waitForNonExistence(timeout: 8)
            XCTAssertTrue(changed, "The hinge must move the reader across the side-pane threshold.")
            XCTAssertTrue(live.waitForExistence(timeout: 8), "Moving the hinge must not reload the page.")
            try waitForVisibleFrame(draft, named: "unsent comment after moving the hinge", timeout: 8)
            XCTAssertEqual(draft.value as? String, words, "Moving the hinge must not change the unsent comment.")

            // XCTest can report a visible control as unhittable after the display
            // moves. Prove usability with input, not just that reported hit point.
            let keyboard = app.keyboards.firstMatch
            print("Duo comment: \(move), field \(draft.frame), keyboard \(keyboard.exists ? keyboard.frame : .zero), AX hit \(draft.isHittable), focus \(draft.hasFocus).")
            if !draft.hasFocus {
                let window = layoutWindow
                var visible = window.frame.intersection(draft.frame)
                if keyboard.exists, visible.intersects(keyboard.frame) {
                    visible.size.height = max(0, keyboard.frame.minY - visible.minY)
                }
                XCTAssertFalse(visible.isEmpty, "Part of the comment editor must remain above the keyboard.")
                let point = window.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: visible.midX - window.frame.minX, dy: visible.midY - window.frame.minY))
                point.tap()
            }
            let marker = beside ? "?" : "!"
            let before = words
            app.typeText(marker)
            let edited = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let value = draft.value as? String else { return false }
                return value.count == before.count + 1 && value.replacingOccurrences(of: marker, with: "") == before
            }, object: nil)
            let tookInput = await XCTWaiter.fulfillment(of: [edited], timeout: 8)
            XCTAssertEqual(tookInput, .completed, "The same unsent editor must accept input after each move.")
            words = try XCTUnwrap(draft.value as? String)
        }

        try await moveHinge("fold", beside: false)
        try await moveHinge("unfold", beside: true)

        // An actual close still removes the reader. Its saved change must be
        // read back by a new page, unlike the ephemeral indicator above.
        try tapVisibleButton("artifacts.detail.close")
        XCTAssertTrue(reader.waitForNonExistence(timeout: 8))
        try tapVisibleButton(cardID, timeout: 24)
        try waitForVisibleFrame(web.staticTexts["Saved page edit restored"].firstMatch, named: "stored page edit")
        XCTAssertFalse(live.exists, "The close/reopen is a real new page, unlike the folding changes.")
    }

    func testFoldedArtifactOpensFromCardAndSwipesBack() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_ARTIFACT_HINGE"] != nil, "Use the isolated Duo recording fixture.")
        let control = try XCTUnwrap(environment["OC_TEST_ARTIFACT_HINGE"].flatMap(URL.init(string:)))
        guard control.scheme == "http", control.host == "127.0.0.1", control.port != nil else { throw Failure.missing }
        let artifact = try XCTUnwrap(environment["OC_TEST_FOLD_ARTIFACT"])
        let project = try XCTUnwrap(environment["OC_TEST_FOLD_PROJECT"])
        // The system preference is already set before launch: normal motion by default,
        // or Reduce Motion on for an opt-in runner with the system preference prepared.
        let motionStatus = environment["OC_TEST_REDUCE_MOTION"] == "1" ? "Reduce Motion on" : "Reduce Motion off"
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeRight
        defer { XCUIDevice.shared.orientation = .portrait }
        // Dark appearance makes any white interstitial frame easy to see in the recording.
        let cardID = try await pairAndShowDuoArtifactCard(control, project: project, artifact: artifact,
                                                        arguments: ["-unbound.appearance", "2"])

        func command(_ path: String) async throws {
            let (_, response) = try await URLSession.shared.data(from: control.appending(path: path))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "The Duo fixture must handle \(path).")
        }

        try await command("fold")
        try await requireFoldedDuo()
        let card = app.buttons[cardID].firstMatch
        try waitForVisibleFrame(card, named: "the card on the folded display", timeout: 24)
        try await command("record-start")

        let reader = app.descendants(matching: .any)["artifacts.detail"].firstMatch
        func openReader() throws {
            try tapVisibleButton(cardID)
            let web = reader.webViews.firstMatch
            try waitForVisibleFrame(web.staticTexts["Page storage ready"].firstMatch,
                                    named: "the folded artifact reader", timeout: 24)
            try waitForVisibleFrame(web.staticTexts[motionStatus].firstMatch, named: "artifact CSS \(motionStatus)")
            XCTAssertFalse(app.descendants(matching: .any)["artifact.divider"].firstMatch.exists)
        }

        func leadingDrag(to fraction: CGFloat) {
            let window = layoutWindow
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.44))
                .withOffset(CGVector(dx: 8, dy: 0))
            let end = window.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.44))
            start.press(forDuration: 0.06, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }

        try openReader()
        leadingDrag(to: 0.12)
        XCTAssertTrue(reader.exists, "A short leading-edge pull must not close the reader.")
        leadingDrag(to: 0.70)
        XCTAssertTrue(reader.waitForNonExistence(timeout: 8), "The leading-edge swipe must close the reader.")
        try waitForVisibleFrame(card, named: "the original card after swiping back")

        try openReader()
        try tapVisibleButton("artifacts.detail.close")
        XCTAssertTrue(reader.waitForNonExistence(timeout: 8), "The Close button must return to the same card.")
        try waitForVisibleFrame(card, named: "the original card after Close")
        print("Duo fixture: folded artifact opened, cancelled a short swipe, closed by swipe, and closed by button (\(motionStatus)).")
        try await command("record-stop")
    }

    func testChromeTakeoverHoldsAcrossDuoLayouts() async throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_CHROME_HINGE"] != nil, "Use the isolated Duo Chrome takeover fixture.")
        let control = try XCTUnwrap(environment["OC_TEST_CHROME_HINGE"].flatMap(URL.init(string:)))
        guard control.scheme == "http", control.host == "127.0.0.1", control.port != nil else { throw Failure.missing }
        let project = try XCTUnwrap(environment["OC_TEST_CHROME_PROJECT"])
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeRight
        defer { XCUIDevice.shared.orientation = .portrait }
        var pairingRequest = URLRequest(url: control.appending(path: "pair"))
        pairingRequest.httpMethod = "POST"
        let (invitation, pairResponse) = try await URLSession.shared.data(for: pairingRequest)
        XCTAssertEqual((pairResponse as? HTTPURLResponse)?.statusCode, 200, "The Chrome fixture must issue a fresh invite.")
        let link = try XCTUnwrap(String(data: invitation, encoding: .utf8))
        try launchAndPair("Chrome fixture", pauseTutorial: true, justIssuedLink: link, secureFixture: true)
        try requireUnfoldedDuo()
        let settings = app.buttons["conversation.settings"].firstMatch
        guard settings.waitForExistence(timeout: 18) else {
            let stillReviewing = app.staticTexts["server.review-address"].firstMatch.exists
            let expired = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[cd] %@", "expired")).firstMatch.exists
            print("Chrome pairing: still reviewing = \(stillReviewing), expired message = \(expired).")
            XCTFail("The Duo did not finish pairing with the isolated Chrome fixture.")
            throw Failure.missing
        }
        print("Duo pairing: entered the connected workbench.")
        try openPairedProject(project, title: "Chrome fold fixture")
        if hasWideSidebar {
            try tapVisibleButton("sidebar.sessions")
        } else {
            try tapVisibleButton("dock.computer")
        }
        try waitForControl(app.buttons["computer.manageServers"].firstMatch, named: "computer-server")
        let takeover = app.buttons["computer.chrome.takeover"].firstMatch
        try waitForVisibleFrame(takeover, named: "server Chrome take over", timeout: 18)
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            takeover.exists && takeover.isEnabled
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 12), .completed,
                       "The fixture's server Chrome row must be ready to take over.")
        try tapVisibleButton("computer.chrome.takeover")

        let screen = app.descendants(matching: .any)["chrome.screen"].firstMatch
        let title = app.descendants(matching: .any)["chrome.title"].firstMatch
        let done = app.buttons["chrome.done"].firstMatch

        func chromeState() async throws -> [String: Any] {
            let (data, response) = try await URLSession.shared.data(from: control.appending(path: "chrome-state"))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "The Chrome fixture must report its hold.")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func waitChromeState(_ description: String, timeout: TimeInterval = 12,
                             until condition: @escaping ([String: Any]) -> Bool) async throws -> [String: Any] {
            let deadline = Date().addingTimeInterval(timeout)
            var last: [String: Any] = [:]
            repeat {
                if let (data, response) = try? await URLSession.shared.data(from: control.appending(path: "chrome-state")),
                   (response as? HTTPURLResponse)?.statusCode == 200,
                   let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    last = object
                    if condition(object) { return object }
                }
                try await Task.sleep(for: .milliseconds(200))
            } while Date() < deadline
            XCTFail("The Chrome fixture never reached \(description): \(last).")
            return last
        }

        func ownership(_ layout: String) throws {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                screen.exists && title.exists && done.exists && done.isEnabled
                    && title.label.contains("You have Chrome")
            }, object: nil)
            let found = XCTWaiter.wait(for: [ready], timeout: 15)
            XCTAssertEqual(found, .completed, "Control ownership and Done must stay visible \(layout); title \(title.label).")
            try waitForVisibleFrame(screen, named: "Chrome takeover screen \(layout)", timeout: 8)
            try waitForVisibleFrame(title, named: "takeover ownership \(layout)", timeout: 8)
            try waitForVisibleFrame(done, named: "takeover Done \(layout)", timeout: 8)
        }

        func requireHeld(_ layout: String) async throws {
            let state = try await chromeState()
            XCTAssertEqual(state["held"] as? Bool, true, "Chrome must stay held \(layout).")
            XCTAssertEqual(state["releases"] as? Int, 0, "A layout change must not release Chrome \(layout).")
            let takes = state["takeTurns"] as? [String] ?? []
            XCTAssertGreaterThanOrEqual(takes.count, 1, "The fixture must have taken Chrome before \(layout).")
            XCTAssertFalse(takes.contains(""), "Each take must carry the turn identifier.")
        }

        func moveHinge(_ move: String, folded: Bool) async throws {
            let (_, response) = try await URLSession.shared.data(from: control.appending(path: move))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "The Duo fixture must handle \(move).")
            if folded {
                try await requireFoldedDuo()
            } else {
                try requireUnfoldedDuo()
            }
        }

        try await ownership("as the takeover opens")
        try await requireHeld("as the takeover opens")

        try await moveHinge("fold", folded: true)
        try await ownership("on the folded Duo")
        try await requireHeld("on the folded Duo")

        try await moveHinge("unfold", folded: false)
        try await ownership("on the unfolded Duo")
        try await requireHeld("on the unfolded Duo")

        XCUIDevice.shared.orientation = .landscapeRight
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = self.layoutWindow.frame
            return frame.width > frame.height && frame.width > 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 12), .completed,
                       "The unfolded Duo must be landscape before rotating.")
        XCUIDevice.shared.orientation = .portrait
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = self.layoutWindow.frame
            return frame.height > frame.width && frame.width > 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 12), .completed, "The unfolded Duo did not rotate to portrait.")
        try await ownership("after rotating to portrait")
        try await requireHeld("after rotating to portrait")

        XCUIDevice.shared.orientation = .landscapeRight
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = self.layoutWindow.frame
            return frame.width > frame.height && frame.width > 0
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 12), .completed, "The unfolded Duo did not rotate back.")
        try await ownership("after rotating back")
        try await requireHeld("after rotating back")

        let before = try await chromeState()
        let takes = before["takeTurns"] as? [String] ?? []
        XCTAssertEqual(Set(takes).count, 1, "Every renewal must keep the same takeover turn.")
        XCTAssertEqual(before["releases"] as? Int, 0, "Only an intentional end may release Chrome.")

        try tapVisibleButton("chrome.done")
        let released = try await waitChromeState("one release on Done") {
            ($0["releases"] as? Int) == 1 && ($0["held"] as? Bool) == false
        }
        let releaseTurns = released["releaseTurns"] as? [String] ?? []
        XCTAssertEqual(releaseTurns.count, 1, "Done must release Chrome exactly once.")
        XCTAssertEqual(releaseTurns.first, takes.last, "The release must belong to the same turn that took Chrome.")
        XCTAssertTrue(screen.waitForNonExistence(timeout: 10), "Done must dismiss the takeover screen.")
        let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            takeover.exists && takeover.isEnabled && takeover.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [returned], timeout: 12), .completed,
                       "The Computer page's Take over control must come back after Done.")
        try await Task.sleep(for: .milliseconds(600))
        let settled = try await chromeState()
        XCTAssertEqual(settled["releases"] as? Int, 1, "Done must release Chrome exactly once, with no trailing release.")
        XCTAssertEqual(settled["held"] as? Bool, false, "Chrome must be free after Done.")
        print("Duo fixture: server Chrome stayed held through folding, unfolding and rotation, and released once on Done.")
    }

    private func pairAndShowDuoArtifactCard(_ control: URL, project: String, artifact: String,
                                           arguments: [String] = []) async throws -> String {
        var pairingRequest = URLRequest(url: control.appending(path: "pair"))
        pairingRequest.httpMethod = "POST"
        let (invitation, response) = try await URLSession.shared.data(for: pairingRequest)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "The stock fixture must issue a fresh invite.")
        let link = try XCTUnwrap(String(data: invitation, encoding: .utf8))
        try launchAndPair("Duo fixture", arguments: arguments, pauseTutorial: true, justIssuedLink: link)
        try requireUnfoldedDuo()
        let settings = app.buttons["conversation.settings"].firstMatch
        guard settings.waitForExistence(timeout: 18) else {
            let stillReviewing = app.staticTexts["server.review-address"].firstMatch.exists
            let expired = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[cd] %@", "expired")).firstMatch.exists
            print("Duo pairing: still reviewing = \(stillReviewing), expired message = \(expired).")
            XCTFail("The Duo did not finish pairing with the isolated server.")
            throw Failure.missing
        }
        print("Duo pairing: entered the connected workbench.")
        try openPairedProject(project, title: "Artifact fold fixture")
        let dock = app.buttons["dock.make"].firstMatch
        let sidebar = app.buttons["sidebar.make"].firstMatch
        let make = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            dock.isHittable || sidebar.isHittable
        }, object: nil)
        let foundMake = await XCTWaiter.fulfillment(of: [make], timeout: 12)
        XCTAssertEqual(foundMake, .completed, "Make must be reachable after pairing.")
        try tapVisibleButton(dock.isHittable ? "dock.make" : "sidebar.make")
        let library = app.buttons["artifacts.files"].firstMatch
        try waitForVisibleFrame(library, named: "the Make library in the selected project", timeout: 16)
        let cardID = "artifacts.item." + artifact
        let card = app.buttons[cardID].firstMatch
        if !card.waitForExistence(timeout: 20) {
            let error = app.descendants(matching: .any)["artifacts.error"].firstMatch
            print("Duo fixture: Make opened but the card had not loaded; library error = \(error.exists).")
            try tapVisibleButton("artifacts.refresh")
        }
        return cardID
    }

    private func requireFoldedDuo() async throws {
        let folded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = self.app.windows.firstMatch.frame
            let short = min(frame.width, frame.height)
            return short > 0 && short < 500 && max(frame.width, frame.height) < 700
        }, object: app)
        let result = await XCTWaiter.fulfillment(of: [folded], timeout: 12)
        XCTAssertEqual(result, .completed, "The simulator did not switch to its outer window.")
        print("Folded Duo window: \(app.windows.firstMatch.frame)")
    }

    private func requireUnfoldedDuo() throws {
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = self.app.windows.firstMatch.frame
            return abs(min(frame.width, frame.height) - 669) <= 3 && abs(max(frame.width, frame.height) - 951) <= 3
        }, object: app)
        guard XCTWaiter.wait(for: [settled], timeout: 8) == .completed else {
            capture("duo-window-not-unfolded")
            XCTFail("The unfolded Duo window should be the 951x669 point inner display, got \(app.windows.firstMatch.frame).")
            throw Failure.missing
        }
        print("Unfolded Duo window: \(app.windows.firstMatch.frame)")
    }

    private func simulatorTrial(unfolded: Bool) throws {
        continueAfterFailure = false
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()"]
        app.launch()
        if unfolded { try requireUnfoldedDuo() }
        let link = app.secureTextFields["server.link"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20))
        XCTAssertTrue(link.isHittable)
        link.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { link.tap() }
        let synthetic = "https://fixture.invalid/auth/connect/pairing_trial"
        link.typeText(synthetic)
        XCTAssertEqual((link.value as? String)?.count, synthetic.count)
        let next = app.buttons["server.confirm"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        next.tap()
        let review = app.staticTexts["server.review-address"].firstMatch
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        XCTAssertEqual(review.label, "https://fixture.invalid")
    }

    func testFirstDayPairingFieldStaysAboveTheKeyboard() throws {
        continueAfterFailure = false
        let mode = ProcessInfo.processInfo.environment["OC_TEST_FIRST_DAY_LAYOUT"]
        try XCTSkipUnless(mode != nil, "Requires the isolated first-day layout proof.")
        let layout = try XCTUnwrap(mode)
        XCTAssertTrue(["landscape", "portrait", "landscape-large-text"].contains(layout))
        let large = layout.hasSuffix("large-text")
        let sideways = layout.hasPrefix("landscape")
        XCUIDevice.shared.orientation = sideways ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()"]
        if large {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        let window = app
        let correctOrientation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let frame = window.frame
            let short = min(frame.width, frame.height), long = max(frame.width, frame.height)
            return (frame.width > frame.height) == sideways && short <= 390 && (667...932).contains(long)
        }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [correctOrientation], timeout: 8), .completed,
                       "A small-phone viewport must be present.")
        let link = app.secureTextFields["server.link"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        func fullyVisible(_ element: XCUIElement, above bottom: CGFloat) -> Bool {
            guard element.exists, element.isHittable else { return false }
            let rect = element.frame
            return !rect.isEmpty && rect.maxY <= bottom && self.app.frame.contains(rect)
        }
        if !large {
            XCTAssertTrue(fullyVisible(link, above: app.frame.maxY), "The empty form must show the whole pairing field.")
        } else {
            for _ in 0..<9 where !fullyVisible(link, above: app.frame.maxY) { app.swipeUp() }
        }
        XCTAssertTrue(fullyVisible(link, above: app.frame.maxY))
        capture("first-day-link-\(layout)")
        link.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8), "One tap must focus the field and open the software keyboard.")
        let aboveKeyboard = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            keyboard.exists && fullyVisible(link, above: keyboard.frame.minY + 1)
        }, object: link)
        XCTAssertEqual(XCTWaiter.wait(for: [aboveKeyboard], timeout: 8), .completed)
        capture("first-day-focused-\(layout)")
        let synthetic = "https://fixture.invalid/auth/connect/pairing_layout"
        link.typeText(synthetic)
        XCTAssertEqual((link.value as? String)?.count, synthetic.count)
        let next = app.buttons["server.confirm"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        let scroller = app.scrollViews.firstMatch
        for _ in 0..<6 {
            // At accessibility sizes scrolling may put the keyboard away; the form must stay usable.
            let keyboardTop = keyboard.exists ? keyboard.frame.minY + 1 : app.frame.maxY
            if fullyVisible(next, above: keyboardTop) { break }
            XCTAssertTrue(scroller.exists, "Continue must be reachable inside the form’s scroll view.")
            let frame = app.frame
            let bottom = keyboard.exists ? keyboard.frame.minY : frame.maxY
            let visible = scroller.frame.intersection(CGRect(x: frame.minX, y: frame.minY,
                width: frame.width, height: max(0, bottom - frame.minY)))
            XCTAssertGreaterThanOrEqual(visible.height, 44)
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let x = visible.midX - frame.minX
            let start = origin.withOffset(CGVector(dx: x, dy: visible.maxY - frame.minY - 12))
            let end = origin.withOffset(CGVector(dx: x, dy: visible.minY - frame.minY + 12))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        if large {
            XCTAssertTrue(fullyVisible(next, above: app.frame.maxY),
                          "Continue must be fully visible and tappable after scrolling at accessibility text sizes.")
            XCTAssertEqual((link.value as? String)?.count, synthetic.count,
                           "The typed link must stay in the field while scrolling.")
        } else {
            XCTAssertTrue(keyboard.exists && fullyVisible(next, above: keyboard.frame.minY + 1),
                          "Continue must be reachable with the keyboard open.")
        }
        capture("first-day-continue-\(layout)")
        next.tap()
        XCTAssertTrue(app.staticTexts["server.review-address"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["server.review-address"].firstMatch.label, "https://fixture.invalid")
        // Stop at review: the placeholder invitation must never be redeemed.
    }

    func testChannelDrawerFromScreenEdge() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let link = try XCTUnwrap(environment["OC_TEST_OVERSCROLL_PAIR"])
        let origin = try XCTUnwrap(URLComponents(string: link))
        guard origin.scheme == "http", origin.host == "127.0.0.1", origin.port != nil,
              origin.user == nil, origin.password == nil, origin.path.hasPrefix("/auth/connect/"),
              origin.query == nil, origin.fragment == nil else {
            XCTFail("Expected an isolated OpenCode loopback pairing link.")
            throw Failure.missing
        }
        var invitation = URLComponents()
        invitation.scheme = "unbound"
        invitation.host = "pair"
        invitation.fragment = link
        let docked = environment["OC_TEST_DRAWER_DOCKED"] == "1"
        XCUIDevice.shared.orientation = docked ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-unbound.setupChecklist.profile", "finished"]
        app.launch()
        app.open(try XCTUnwrap(invitation.url))
        try tap("server.confirm")
        let heading = app.buttons["conversation.project"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        let sidebar = app.buttons["sidebar.everything"].firstMatch
        let menu = app.buttons["conversation.sidebar"].firstMatch
        let frame = app.frame
        func swipe(from x: CGFloat, to endX: CGFloat, dy: CGFloat = 0,
                   velocity: XCUIGestureVelocity = .slow) {
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let y = frame.height * 0.53
            origin.withOffset(CGVector(dx: x, dy: y))
                .press(forDuration: 0.08, thenDragTo: origin.withOffset(CGVector(dx: endX, dy: y + dy)),
                       withVelocity: velocity, thenHoldForDuration: 0.20)
        }
        if docked {
            XCTAssertTrue(sidebar.isHittable)
            swipe(from: 235, to: 4)
            XCTAssertTrue(sidebar.isHittable, "A swipe must not close the iPad's docked channel list.")
            swipe(from: 4, to: 235)
            XCTAssertTrue(sidebar.isHittable)
            return
        }

        XCTAssertTrue(menu.isHittable)
        XCTAssertFalse(sidebar.exists)
        // On Duo, XCTest's default hit point can be in a transparent corner of this circular button.
        menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(sidebar.waitForExistence(timeout: 4), "The menu button should still open the same drawer.")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.53)).tap()
        XCTAssertTrue(sidebar.waitForNonExistence(timeout: 5), "Tapping outside should close the drawer.")

        swipe(from: 55, to: min(300, frame.width - 3))
        XCTAssertFalse(sidebar.exists, "An interior swipe belongs to the conversation.")
        swipe(from: 4, to: 22, dy: -150)
        XCTAssertFalse(sidebar.exists, "A mostly vertical swipe should scroll instead of opening the list.")
        swipe(from: 4, to: 52)
        XCTAssertFalse(sidebar.exists, "An unfinished pull should snap closed.")
        swipe(from: 40, to: min(285, frame.width - 3))
        XCTAssertTrue(sidebar.waitForExistence(timeout: 4), "A swipe near the left bezel should open the channel list.")
        swipe(from: 235, to: 4)
        XCTAssertTrue(sidebar.waitForNonExistence(timeout: 5), "A left swipe should still close the drawer.")
        swipe(from: 4, to: 249, velocity: .fast)
        XCTAssertTrue(sidebar.waitForExistence(timeout: 4), "A fast swipe at the bezel should open the channel list.")
        capture("channel-drawer-from-screen-edge")
    }

    func testBottomOverscrollStaysInConversation() throws {
        continueAfterFailure = false
        try launchAndPair("OC_TEST_OVERSCROLL_PAIR")
        let heading = app.buttons["conversation.project"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        try tap("conversation.sidebar")
        let unread = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_OVERSCROLL_UNREAD"])
        let next = app.buttons["session." + unread].firstMatch
        let unreadValue = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "Unread work"),
                                                     object: next)
        XCTAssertEqual(XCTWaiter.wait(for: [unreadValue], timeout: 12), .completed)
        try tap("sidebar.everything")
        let everything = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Everything"), object: heading)
        XCTAssertEqual(XCTWaiter.wait(for: [everything], timeout: 10), .completed)

        let latest = app.buttons["conversation.latest"].firstMatch
        if latest.exists { latest.tap() }
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.79))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.22))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.45)
        XCTAssertEqual(heading.label, "Everything", "Bottom overscroll must not open the unread channel.")
        XCTAssertFalse(app.staticTexts["Pull up to open"].exists)
        XCTAssertFalse(app.staticTexts["Release to open"].exists)
        XCTAssertFalse(latest.exists, "Ordinary bounce should settle at the latest message.")
        capture("bottom-overscroll-stays-in-conversation")
    }

    /// Every paragraph of the fixture starts with a marker, so the line at the top of the screen has a name and a height.
    func testComingBackShowsTheSameLine() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_CHAT_RETURN_PAIR"] != nil, "Use the isolated --chat-return fixture.")
        // Report every way back, not only the first that fails.
        continueAfterFailure = true
        let log = try XCTUnwrap(fixture["OC_TEST_CHAT_RETURN_LOG"]), other = try XCTUnwrap(fixture["OC_TEST_CHAT_RETURN_OTHER"])
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_CHAT_RETURN_PAIR")

        struct Line { let marker: String; let y: CGFloat; let height: CGFloat }
        struct Page { let lines: [Line]; let away: Bool; let size: CGSize }
        let header = app.buttons["conversation.settings"].firstMatch
        let latest = app.buttons["conversation.latest"].firstMatch
        /// One picture of the accessibility tree, so all lines come from the same moment.
        func page() throws -> Page {
            var lines: [Line] = [], away = false
            let root = try app.snapshot()
            func look(_ element: any XCUIElementSnapshot) {
                if element.identifier == "conversation.latest" { away = true }
                if element.elementType == .staticText, element.label.hasPrefix("Marker "), !element.frame.isEmpty {
                    lines.append(Line(marker: String(element.label.prefix(12)), y: element.frame.minY, height: element.frame.height))
                }
                for child in element.children { look(child) }
            }
            look(root)
            return Page(lines: lines.sorted { $0.y < $1.y }, away: away, size: root.frame.size)
        }
        func settled(_ name: String) async throws -> Page {
            var before = try page()
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(350))
                let next = try page()
                if !next.lines.isEmpty, next.lines.map(\.y) == before.lines.map(\.y) { return next }
                before = next
            }
            XCTFail("\(name): the conversation never came to rest.")
            return before
        }
        /// The paragraph at the top edge of what can be read.
        func top(_ page: Page) throws -> Line {
            let edge = header.frame.maxY + 8
            return try XCTUnwrap(page.lines.first { $0.y + $0.height > edge }, "No marked paragraph is on screen.")
        }
        func openSession(_ id: String) throws {
            if !app.buttons["session." + id].firstMatch.exists { try tap("conversation.sidebar") }
            try tap("session." + id)
        }
        func drag(_ points: CGFloat) {
            let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            middle.withOffset(CGVector(dx: 0, dy: -points / 2))
                .press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: points / 2)),
                       withVelocity: .default, thenHoldForDuration: 0.15)
        }
        func relaunch() {
            app.terminate()
            app.launchArguments = []
            app.launch()
        }

        var report: [String] = []
        /// `exact` points for the same width. Another width puts other words in a line, so there the same paragraph has to be at the edge.
        func check(_ name: String, _ before: Page, atEnd: Bool = false, _ goAndReturn: () async throws -> Void) async throws {
            try await goAndReturn()
            let first = try page(), after = try await settled(name)
            let line = try atEnd ? XCTUnwrap(before.lines.last) : top(before)
            func off(_ page: Page) -> CGFloat? { page.lines.first { $0.marker == line.marker }.map { $0.y - line.y } }
            let words = { (value: CGFloat?) in value.map { String(format: "%.1f", $0) } ?? "gone" }
            let result = "RETURN \(name): \(line.marker) y=\(line.y) first=\(words(off(first))) settled=\(words(off(after))) latest \(before.away)->\(after.away)"
            report.append(result)
            print(result)
            // Partway through the newest reply, coming back makes that line a place like any other, with the way to the end on screen.
            guard let settledOff = off(after), abs(settledOff) <= 2, before.away == after.away || (after.away && !atEnd) else {
                capture("return-off-" + name)
                XCTFail(result)
                return
            }
        }
        func everyWay(_ place: String, atEnd: Bool = false) async throws {
            let still = try await settled(place)
            capture("return-" + place)
            // Nothing happens here. A difference means the measuring itself is off.
            try await check(place + "-control", still, atEnd: atEnd) { try await Task.sleep(for: .seconds(1)) }
            try await check(place + "-left-the-app", still, atEnd: atEnd) {
                XCUIDevice.shared.press(.home)
                try await Task.sleep(for: .seconds(3))
                app.activate()
                _ = header.waitForExistence(timeout: 10)
            }
            try await check(place + "-other-chat", still, atEnd: atEnd) {
                try openSession(other)
                XCTAssertTrue(app.staticTexts["The garden list is ready."].firstMatch.waitForExistence(timeout: 10))
                try openSession(log)
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker '")).firstMatch.waitForExistence(timeout: 10))
            }
            try await check(place + "-turned", still, atEnd: atEnd) {
                XCUIDevice.shared.orientation = .landscapeLeft
                try await Task.sleep(for: .seconds(1))
                let sideways = try await settled(place + "-sideways")
                XCTAssertGreaterThan(sideways.size.width, sideways.size.height, "The screen must really turn.")
                let line = try atEnd ? XCTUnwrap(still.lines.last) : top(still)
                let edge = header.frame.maxY + 8, found = sideways.lines.first { $0.marker == line.marker }
                let result = "RETURN \(place)-sideways: \(line.marker) y=\(found?.y ?? -1) height=\(found?.height ?? -1) edge=\(edge)"
                report.append(result)
                print(result)
                capture("return-" + place + "-sideways")
                if atEnd {
                    XCTAssertFalse(sideways.away, result)
                } else if let found {
                    XCTAssertTrue(found.y < edge + 60 && found.y + found.height > edge - 30, result)
                } else {
                    XCTFail(result)
                }
                XCUIDevice.shared.orientation = .portrait
                try await Task.sleep(for: .seconds(1))
            }
            try await check(place + "-restart", still, atEnd: atEnd) {
                XCUIDevice.shared.press(.home)
                try await Task.sleep(for: .seconds(2))
                relaunch()
                _ = header.waitForExistence(timeout: 18)
                try await Task.sleep(for: .seconds(4))
            }
        }

        try openSession(log)
        let last = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker 18-'")).firstMatch
        try waitForVisibleFrame(last, named: "the end of the harbor log", timeout: 25)
        if latest.exists { latest.tap() }
        try await everyWay("end", atEnd: true)

        for distance in [230, 420] as [CGFloat] {
            drag(distance)
            let place = try await settled("swipe")
            XCTAssertTrue(place.away, "The swipe must leave the end.")
            try await everyWay("up-\(Int(distance))")
        }

        // A picture and an artifact each cover the whole screen for a while. Then the reader swipes on and leaves.
        let picture = app.buttons.matching(NSPredicate(format: "label == 'Picture 2 of 2'")).firstMatch
        let map = app.links["Harbor map"].firstMatch, close = app.buttons["artifacts.detail.close"].firstMatch
        func readable(_ element: XCUIElement) -> Bool {
            element.exists && element.frame.minY > header.frame.maxY + 8 && element.frame.maxY < app.frame.height - 170
        }
        if latest.exists { latest.tap() }
        for _ in 0..<12 where !(readable(picture) && readable(map)) { drag(260) }
        let uncovered = try await settled("covered")
        XCTAssertTrue(uncovered.away && readable(picture) && readable(map), "The picture and the link must be on screen, away from the end.")
        for (name, element) in [("picture", picture), ("artifact", map)] {
            try await check("covered-by-" + name, uncovered) {
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                try waitForVisibleFrame(close, named: name, timeout: 15)
                try await Task.sleep(for: .seconds(1))
                capture("return-covered-by-" + name)
                close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                XCTAssertTrue(close.waitForNonExistence(timeout: 8), "Close must bring the conversation back from the \(name).")
            }
        }
        drag(180)
        try await everyWay("covered-and-swiped")

        // A reply longer than the screen shows from its first line. Then the reader goes on partway.
        if latest.exists { latest.tap() }
        let field = app.descendants(matching: .any)["conversation.composer"].firstMatch
        field.tap()
        field.typeText("Please read the whole week.")
        try tap("conversation.send")
        // A whole reply is one text, much taller than the screen. A tap in its middle would be off screen.
        let long = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Marker 90-26'")).firstMatch
        XCTAssertTrue(long.waitForExistence(timeout: 25))
        let reply = try await settled("the long reply"), start = try top(reply)
        XCTAssertTrue(start.marker.hasPrefix("Marker 90-"), "The new reply must show from its first line, not \(start.marker).")
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.midX, dy: max(start.y, header.frame.maxY + 8) + 40)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 6))
        try await everyWay("first-line")
        drag(-310)
        try await everyWay("partway")

        // Far back in a longer conversation: scroll steadily down to its end, then go back there and tap once for the newest.
        let winter = try XCTUnwrap(fixture["OC_TEST_CHAT_RETURN_LONG"])
        try openSession(winter)
        try waitForVisibleFrame(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker 78-'")).firstMatch,
                                named: "the end of the winter log", timeout: 25)
        func shown(_ page: Page) -> [Line] {
            page.lines.filter { $0.y + $0.height > header.frame.maxY + 8 && $0.y < page.size.height - 170 }
        }
        func number(_ line: Line) -> Int { Int(line.marker.dropFirst(7).prefix(2)) ?? 0 }
        func farBackAndReturn(_ name: String) async throws {
            let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            for _ in 0..<40 {
                if let line = try shown(page()).first, number(line) <= 50 { break }
                middle.withOffset(CGVector(dx: 0, dy: -180))
                    .press(forDuration: 0.02, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: 200)), withVelocity: .fast, thenHoldForDuration: 0)
            }
            let still = try await settled(name)
            XCTAssertLessThanOrEqual(try number(top(still)), 50, "It must be far back.")
            try await check(name + "-other-chat", still) {
                try openSession(other)
                XCTAssertTrue(app.staticTexts["The garden list is ready."].firstMatch.waitForExistence(timeout: 10))
                try openSession(winter)
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker '")).firstMatch.waitForExistence(timeout: 10))
            }
        }
        try await farBackAndReturn("far-back")
        print("RETURN steady scroll starts")
        var now = try page(), drags = 0
        while now.away, drags < 110 {
            drag(-440)
            drags += 1
            let next = try page()
            if shown(next).isEmpty { capture("return-blank-\(drags)") }
            XCTAssertFalse(shown(next).isEmpty, "Nothing is on screen after drag \(drags).")
            if let before = shown(now).first, let after = shown(next).first {
                XCTAssertGreaterThanOrEqual(number(after), number(before), "Drag \(drags) went back up.")
            }
            now = next
        }
        print("RETURN steady scroll ends after \(drags) drags")
        XCTAssertFalse(now.away, "Scrolling on must reach the end.")
        XCTAssertEqual(shown(now).last.map(number), 78, "The newest reply must be at the end.")
        capture("return-scrolled-to-the-end")

        try await farBackAndReturn("far-back-again")
        latest.tap()
        let newest = try await settled("newest")
        XCTAssertFalse(newest.away, "One tap must be enough.")
        XCTAssertEqual(shown(newest).last.map(number), 78, "One tap must show the newest reply.")
        capture("return-newest-after-one-tap")

        let receipt = XCTAttachment(string: report.joined(separator: "\n"))
        receipt.name = "return-lines"
        receipt.lifetime = .keepAlways
        add(receipt)
    }

    func testChatSwipesReplyOpenTasksAndRespectHorizontalScrolling() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_CHAT_SWIPES_PAIR"] != nil, "Use the isolated --chat-swipes fixture.")
        let wide = environment["OC_TEST_CHAT_SWIPES_DEVICE"] == "tablet"
        XCUIDevice.shared.orientation = wide ? .landscapeLeft : .portrait
        defer { if wide { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_CHAT_SWIPES_PAIR", arguments: ["-unbound.tablet.taskPanel", "<integer>0</integer>"])

        let words = "The launch checklist is ready."
        let reply = app.staticTexts[words].firstMatch
        let quote = app.descendants(matching: .any)["conversation.quote"].firstMatch
        let keyboard = app.keyboards.firstMatch
        let quotedWords = quote.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
        let tasks = app.buttons["tasks.chat.close"].firstMatch
        let sidebar = app.buttons["sidebar.everything"].firstMatch
        let table = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Table")).firstMatch
        let cell = app.staticTexts["Review: Needs approval"].firstMatch
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try waitForVisibleFrame(reply, named: "launch checklist reply", timeout: 20)
        try waitForVisibleFrame(table, named: "launch checklist table")
        try waitForVisibleFrame(cell, named: "launch checklist table cell")
        if wide {
            try waitForVisibleFrame(sidebar, named: "wide iPad sidebar")
            XCTAssertTrue(hasWideSidebar, "This test needs the iPad layout with the sidebar beside chat.")
        }
        if tasks.exists { try closeTasks() }

        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            let window = app.frame
            return app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: x - window.minX, dy: y - window.minY))
        }
        func slide(from x: CGFloat, at y: CGFloat, by distance: CGFloat, short: Bool = false) {
            point(x, y).press(forDuration: 0.04, thenDragTo: point(x + distance, y),
                              withVelocity: short ? .slow : .fast, thenHoldForDuration: 0.18)
        }
        func assertChatOnly(_ gesture: String) {
            XCTAssertFalse(quote.exists, "\(gesture) must not start a reply.")
            XCTAssertFalse(tasks.exists, "\(gesture) must not open Tasks.")
            XCTAssertEqual(sidebar.exists && sidebar.isHittable, wide, "\(gesture) must not change the sidebar.")
        }
        func transcript() throws -> CGRect {
            let row = reply.frame
            let tableFrame = table.frame
            return try XCTUnwrap(app.scrollViews.allElementsBoundByIndex.map(\.frame).first {
                $0.contains(CGPoint(x: row.midX, y: row.midY)) &&
                $0.minY <= tableFrame.minY && $0.maxY > tableFrame.maxY
            }, "Couldn’t find the vertical scroll view that contains the message and table.")
        }

        assertChatOnly("Opening the fixture")
        capture("chat-swipes-00-ready")
        print("CHAT-SWIPES begin \(Date().timeIntervalSince1970)")
        let message = reply.frame
        let messageX = max(app.frame.minX + 56, message.minX + 12)
        slide(from: messageX, at: message.midY, by: 65, short: true)
        assertChatOnly("Releasing a short right drag")
        XCTAssertEqual(reply.frame.minX, message.minX, accuracy: 2, "The cancelled reply must return to its original position.")
        capture("chat-swipes-01-short-right-cancelled")

        slide(from: messageX, at: message.midY, by: 154)
        XCTAssertTrue(quotedWords.waitForExistence(timeout: 6), "A right swipe must quote the exact message that was dragged.")
        XCTAssertFalse(tasks.exists)
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6), "Swipe Reply must focus the composer.")
        capture("chat-swipes-02-reply-quote")
        try tap("conversation.quote.remove")
        XCTAssertTrue(quote.waitForNonExistence(timeout: 5))
        // Keep the keyboard open, but give the earlier user message room below the top bar.
        // An accessibility frame behind the translucent bar isn't a usable swipe start.
        if !wide {
            let prompt = "Could you share the launch checklist?"
            let ownerMessage = app.staticTexts[prompt].firstMatch
            try waitForVisibleFrame(ownerMessage, named: "owner’s launch checklist message")
            XCTAssertTrue(keyboard.exists, "Keep the keyboard open for the owner’s message swipe.")
            let owner = ownerMessage.frame
            let header = app.buttons["conversation.project"].firstMatch.frame
            XCTAssertGreaterThan(owner.midY, header.maxY + 18, "Start on the message, below the top bar.")
            let ownerX = owner.minX + min(12, owner.width / 2)
            slide(from: ownerX, at: owner.midY, by: min(140, app.frame.maxX - ownerX - 12))
            let quotedPrompt = quote.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", prompt)).firstMatch
            XCTAssertTrue(quotedPrompt.waitForExistence(timeout: 6), "A right swipe on the owner’s message must quote it too.")
            try tap("conversation.quote.remove")
            XCTAssertTrue(quote.waitForNonExistence(timeout: 5))
        }
        if keyboard.exists {
            let row = wide ? cell.frame : reply.frame
            point(row.midX, row.midY).tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6), "Tapping the transcript should put away the reply keyboard.")
        }
        try waitForVisibleFrame(table, named: "checklist after clearing reply")

        let viewport = try transcript()
        // Below the final table and above the composer: this stroke starts on
        // transcript space, not a message, the dock, or a horizontal scroller.
        let tableBottom = table.frame.maxY
        let bottom = min(viewport.maxY, composer.frame.minY)
        XCTAssertGreaterThan(bottom - tableBottom, 18, "The fixture must leave a blank strip of transcript.")
        let blankY = (tableBottom + bottom) / 2
        let blankX = viewport.midX + 56
        slide(from: blankX, at: blankY, by: -65, short: true)
        assertChatOnly("Releasing a short left drag")
        capture("chat-swipes-03-short-left-cancelled")

        slide(from: blankX, at: blankY, by: -154)
        try waitForVisibleFrame(tasks, named: "Tasks opened by a left swipe")
        XCTAssertFalse(quote.exists)
        if wide {
            XCTAssertTrue(sidebar.isHittable, "Opening Tasks on the wide iPad must keep its sidebar.")
            try waitForVisibleFrame(reply, named: "conversation beside the iPad Tasks panel")
        }
        capture("chat-swipes-04-tasks")
        try closeTasks()
        try waitForVisibleFrame(cell, named: "checklist after closing Tasks")
        assertChatOnly("Returning to chat")

        let tableFrame = table.frame.intersection(try transcript()).intersection(app.frame)
        let tableY = cell.frame.midY
        XCTAssertGreaterThan(tableFrame.width, 240)
        XCTAssertTrue(tableFrame.contains(CGPoint(x: tableFrame.midX, y: tableY)))
        let originalX = cell.frame.midX
        slide(from: tableFrame.maxX - 24, at: tableY, by: -144)
        assertChatOnly("Scrolling the table toward later columns")
        let later = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            cell.exists && cell.frame.midX < originalX - 36
        }, object: cell)
        XCTAssertEqual(XCTWaiter.wait(for: [later], timeout: 4), .completed,
                       "A left drag over the table must move its cells instead of opening Tasks.")
        capture("chat-swipes-05-table-scrolled")

        let scrolledX = cell.frame.midX
        slide(from: tableFrame.minX + 48, at: tableY, by: 144)
        assertChatOnly("Scrolling the table back toward its first column")
        let earlier = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            cell.exists && cell.frame.midX > scrolledX + 36
        }, object: cell)
        XCTAssertEqual(XCTWaiter.wait(for: [earlier], timeout: 4), .completed,
                       "A right drag over the table must move its cells instead of quoting the message.")

        if wide {
            XCTAssertTrue(sidebar.isHittable, "The sidebar must remain shown in the wide iPad layout.")
        } else {
            let window = app.frame
            // The same full-width reply just produced a quote from outside the strip.
            // From inside it a right drag should only open the drawer.
            slide(from: window.minX + 40, at: reply.frame.midY, by: window.width * 0.66)
            try waitForVisibleFrame(sidebar, named: "iPhone sidebar opened from the left edge")
            XCTAssertTrue(sidebar.isHittable)
            XCTAssertFalse(quote.exists, "The drawer edge must not start a reply.")
        }
        capture("chat-swipes-06-sidebar")
        print("CHAT-SWIPES end \(Date().timeIntervalSince1970)")
    }


    /// A back arrow and a swipe from the leading edge do the same thing on a task page and on
    /// the page pushed from it. The previous screen stays under the finger until the swipe commits.
    func testTaskPageAndChangesSwipeBack() throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_SWIPE_BACK_PAIR"] != nil, "Use the isolated --swipe-back fixture.")
        let task = try XCTUnwrap(fixture["OC_TEST_SWIPE_BACK_TASK"])
        let taskTitle = try XCTUnwrap(fixture["OC_TEST_SWIPE_BACK_TASK_TITLE"])
        XCUIDevice.shared.orientation = .portrait
        try launchAndPair("OC_TEST_SWIPE_BACK_PAIR", pauseTutorial: true)
        try waitForVisibleFrame(app.buttons["conversation.project"].firstMatch, named: "paired conversation", timeout: 24)

        func windowPoint(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            let window = layoutWindow.frame
            return layoutWindow.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: x - window.minX, dy: y - window.minY))
        }
        func edgeSwipe(from x: CGFloat, at y: CGFloat, to distance: CGFloat,
                       velocity: XCUIGestureVelocity, hold: TimeInterval) {
            let start = windowPoint(x, y)
            let end = windowPoint(x + distance, y)
            start.press(forDuration: 0.06, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: hold)
        }
        func record(_ path: String) {
            guard let base = fixture["OC_TEST_SWIPE_RECORD"], let url = URL(string: base + path) else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            let done = expectation(description: "record " + path)
            URLSession.shared.dataTask(with: request) { _, _, _ in done.fulfill() }.resume()
            wait(for: [done], timeout: 20)
        }

        try openTasks()
        let row = app.buttons["tasks.row." + task].firstMatch
        try waitForVisibleFrame(row, named: "task-row", timeout: 12)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let title = app.staticTexts["tasks.progress.title"].firstMatch
        try waitForVisibleFrame(title, named: "task-page-heading", timeout: 12)
        XCTAssertEqual(title.label, taskTitle)
        try waitForVisibleFrame(app.descendants(matching: .any)["tasks.progress.replyField"].firstMatch,
                                named: "task-reply-field")
        capture("swipe-back-00-task-page")

        let window = layoutWindow.frame
        let edgeY = window.midY
        // A docked sidebar starts the page farther in; its own leading edge is what the gesture uses.
        func pageEdge(_ anchor: XCUIElement) -> CGFloat {
            let frame = anchor.frame
            guard !frame.isEmpty else { return window.minX + 4 }
            return max(window.minX + 4, frame.minX - 10)
        }
        record("/record-start")
        // Letting go early returns to the same page with its content still in place.
        edgeSwipe(from: pageEdge(title), at: edgeY, to: window.width * 0.22, velocity: .slow, hold: 0.3)
        XCTAssertTrue(title.exists, "Releasing an edge swipe early must leave the task page open.")
        XCTAssertEqual(title.label, taskTitle)
        capture("swipe-back-01-cancelled")

        // A full swipe from the leading edge goes back to the task list.
        edgeSwipe(from: pageEdge(title), at: edgeY, to: window.width * 0.78, velocity: .fast, hold: 0.05)
        XCTAssertTrue(title.waitForNonExistence(timeout: 8), "The leading-edge swipe must return to the task list.")
        try waitForVisibleFrame(row, named: "task-row-after-swipe")
        record("/record-stop")
        capture("swipe-back-02-task-list")

        // A page pushed from the task page uses the same system back gesture.
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try waitForVisibleFrame(title, named: "task-page-reopened", timeout: 12)
        try tapVisibleButton("tasks.progress.options")
        let links = app.buttons["Links and files"].firstMatch
        try waitForVisibleFrame(links, named: "task-links-menu", timeout: 8)
        links.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let changesItem = app.buttons["Changes"].firstMatch
        try waitForVisibleFrame(changesItem, named: "task-changes-menu", timeout: 8)
        changesItem.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let changesBar = app.navigationBars["Changes"].firstMatch
        try waitForVisibleFrame(changesBar, named: "task-changes-page", timeout: 12)
        capture("swipe-back-03-changes")

        edgeSwipe(from: max(window.minX + 4, changesBar.frame.minX + 4), at: edgeY + 40,
                  to: window.width * 0.78, velocity: .fast, hold: 0.05)
        XCTAssertTrue(changesBar.waitForNonExistence(timeout: 8), "The leading-edge swipe must leave Changes.")
        try waitForVisibleFrame(title, named: "task-page-after-changes", timeout: 8)
        XCTAssertEqual(title.label, taskTitle)
        capture("swipe-back-04-task-page-again")

        // The task's own chat has a back arrow to the task page. Its edge swipe does the same.
        try tapVisibleButton("tasks.progress.chat")
        let chatBack = app.buttons["chat.parent"].firstMatch
        try waitForVisibleFrame(chatBack, named: "task-chat-back", timeout: 12)
        capture("swipe-back-05-task-chat")
        edgeSwipe(from: pageEdge(chatBack), at: edgeY + 40, to: window.width * 0.78, velocity: .fast, hold: 0.05)
        XCTAssertTrue(chatBack.waitForNonExistence(timeout: 8), "The edge swipe must leave the task's chat.")
        try waitForVisibleFrame(title, named: "task-page-after-chat", timeout: 8)
        XCTAssertEqual(title.label, taskTitle)
        capture("swipe-back-06-task-page-after-chat")

        // The task page's own edge swipe still returns to the list, and the list keeps its place.
        edgeSwipe(from: pageEdge(title), at: edgeY, to: window.width * 0.78, velocity: .fast, hold: 0.05)
        XCTAssertTrue(title.waitForNonExistence(timeout: 8), "The task page must still close by its edge swipe.")
        try waitForVisibleFrame(row, named: "task-row-restored")
        print("SWIPE-BACK task page, Changes and the task chat passed.")
    }

    func testOnePreviewDoesNotReplaceTheChoices() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_PREVIEW_MODE"] != nil, "Use the isolated --choice-previews fixture.")
        let mode = try XCTUnwrap(fixture["OC_TEST_PREVIEW_MODE"])
        let unfolded = fixture["OC_TEST_DUO_UNFOLDED"] == "1"
        continueAfterFailure = false
        try launchAndPair("OC_TEST_DECISION_PAIR")
        try waitForControl(app.buttons["conversation.settings"].firstMatch, named: "paired chat")
        if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
        if mode == "popup" {
            try tap("sidebar.everything")
            try tap("chat.pin")
            try waitForVisibleFrame(app.descendants(matching: .any)["needs.list"].firstMatch, named: "Needs You")
        } else {
            try tap("session." + XCTUnwrap(fixture["OC_TEST_DECISION_PROJECT"]))
        }
        let card = app.descendants(matching: .any)["opencode.form"].firstMatch
        try waitForVisibleFrame(card, named: "first question")
        try tap("opencode.form.own")
        let editor = card.descendants(matching: .any)["opencode.form.text"].firstMatch
        try waitForControl(editor, named: "custom answer")
        editor.tap()
        editor.typeText("A custom first answer")
        try tap("opencode.form.next")
        func choices(_ key: String) throws -> ([String], [XCUIElement]) {
            let json = try XCTUnwrap(fixture[key])
            let labels = try JSONDecoder().decode([String].self, from: Data(json.utf8))
            return (labels, labels.map { label in
                card.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
            })
        }
        let previews = card.buttons.matching(identifier: "opencode.form.preview")
        let preview = previews.firstMatch
        let header = app.buttons["conversation.settings"].firstMatch
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let keyboard = app.keyboards.firstMatch

        func readingRoom() -> CGRect {
            let window = layoutWindow.frame
            let top = header.exists ? header.frame.maxY : window.minY + 54
            let bottom = min(composer.exists ? composer.frame.minY : window.maxY - 24,
                             keyboard.exists ? keyboard.frame.minY : window.maxY)
            return CGRect(x: window.minX, y: top, width: window.width, height: max(0, bottom - top))
        }

        func clearsChrome(_ control: XCUIElement) -> Bool {
            control.exists && !control.frame.isEmpty && readingRoom().insetBy(dx: 0, dy: -1).contains(control.frame)
        }

        func reveal(_ control: XCUIElement, named name: String, withKeyboard: Bool = false) throws {
            func visible() -> Bool {
                (!withKeyboard || keyboard.exists) && clearsChrome(control) && control.isHittable
            }
            for _ in 0..<5 {
                if visible() { return }
                let room = readingRoom()
                guard room.height > 90, !withKeyboard || keyboard.exists else { break }
                let toLater = !control.exists || control.frame.minY >= room.minY
                let window = layoutWindow.frame
                let origin = layoutWindow.coordinate(withNormalizedOffset: .zero)
                // On a split window its midpoint can land in the sidebar or
                // along the chat's edge. Drag in the column that owns the row.
                let pointX: CGFloat
                if unfolded, control.exists, !control.frame.isEmpty {
                    pointX = control.frame.midX
                } else if unfolded, composer.exists, !composer.frame.isEmpty {
                    pointX = composer.frame.midX
                } else {
                    pointX = room.midX
                }
                let x = min(room.maxX - 20, max(room.minX + 20, pointX)) - window.minX
                let top = room.minY + 26 - window.minY, bottom = room.maxY - 26 - window.minY
                let overflow = toLater ? control.frame.maxY - room.maxY : room.minY - control.frame.minY
                let distance = control.exists ? min(bottom - top, max(80, overflow + 32)) : (bottom - top) * 0.7
                let start = origin.withOffset(CGVector(dx: x, dy: toLater ? bottom : top))
                let end = origin.withOffset(CGVector(dx: x, dy: toLater ? bottom - distance : top + distance))
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
            }
            if visible() { return }
            capture("obscured-" + name)
            let row = control.exists ? "row frame: \(control.frame), hittable: \(control.isHittable)" : "row is absent"
            XCTFail("Could not scroll \(name) clear of chat chrome. Reading room: \(readingRoom()); \(row).")
            throw Failure.missing
        }

        func shows(_ label: String) -> XCUIElement {
            previews.matching(NSPredicate(format: "label == %@", "Open preview: " + label)).firstMatch
        }

        func openPreview(body: String) throws {
            try waitForVisibleFrame(preview, named: "one preview")
            XCTAssertEqual(previews.count, 1)
            let inset = min(22, preview.frame.height / 2)
            if mode != "popup", header.exists {
                XCTAssertGreaterThan(preview.frame.maxY - inset, header.frame.maxY, "The caption must clear the pinned header.")
            }
            preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1 - inset / preview.frame.height)).tap()
            try waitForVisibleFrame(app.webViews.staticTexts[body].firstMatch, named: "native artifact body")
            try tap("artifacts.detail.close")
        }

        // The invented portrait has a mint canvas. Wait for content, not just the frame, to fill the preview.
        func portraitFillsItsPreview() -> Bool {
            guard clearsChrome(preview), let image = preview.screenshot().image.cgImage else { return false }
            for fraction in [0.18, 0.29, 0.4] {
                let y = Int(Double(image.height) * fraction)
                guard let strip = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: 1)) else { continue }
                var rgba = [UInt8](repeating: 0, count: strip.width * 4)
                let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
                    guard let context = CGContext(data: raw.baseAddress, width: strip.width, height: 1,
                                                  bitsPerComponent: 8, bytesPerRow: strip.width * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                    context.draw(strip, in: CGRect(x: 0, y: 0, width: strip.width, height: 1))
                    return true
                }
                guard drawn else { continue }
                var mint = 0
                for offset in stride(from: 0, to: rgba.count, by: 4) {
                    let red = Int(rgba[offset])
                    let green = Int(rgba[offset + 1])
                    let blue = Int(rgba[offset + 2])
                    if abs(red - 213) < 12, abs(green - 232) < 12, abs(blue - 222) < 12, green - red > 9 {
                        mint += 1
                    }
                }
                if Double(mint) / Double(strip.width) >= 0.72 { return true }
            }
            return false
        }

        let (names, options) = try choices("OC_TEST_PREVIEW_CHOICES")
        if mode == "distinct" || mode == "sequence" {
            if mode == "sequence" {
                XCTAssertTrue(shows(names[0]).waitForExistence(timeout: 10), "Expected the recommended preview without scrolling.")
                let fullPortrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in portraitFillsItsPreview() }, object: nil)
                let filled = XCTWaiter.wait(for: [fullPortrait], timeout: 10)
                capture("question-preview-after")
                XCTAssertGreaterThanOrEqual(preview.frame.height, 240)
                if app.frame.width < 500 { XCTAssertLessThanOrEqual(preview.frame.height, 280.5) }
                XCTAssertEqual(filled, .completed, "The portrait must fill the preview, not just have a tall frame.")
                XCTAssertTrue(clearsChrome(options[0]) && options[0].isHittable, "The first choice must be visible before scrolling.")
                print("Question preview: \(preview.frame.width) x \(preview.frame.height) pt; first choice clear before scrolling.")
            } else {
                try reveal(shows(names[0]), named: "recommended-preview")
            }
            XCTAssertEqual(previews.count, 1)
            let size = preview.frame.size
            preview.swipeLeft()
            try waitForControl(shows(names[1]), named: "next preview, not an answer")
            XCTAssertFalse(options[1].isSelected)
            preview.swipeLeft()
            try waitForControl(shows(names[2]), named: "third preview, not an answer")
            XCTAssertFalse(options[2].isSelected)
            try openPreview(body: mode == "sequence" ? "Fixture mockup 3" : "Mockup 3")
            for (index, option) in options.enumerated() {
                try reveal(option, named: "choice-\(index)")
                XCTAssertGreaterThanOrEqual(option.frame.width, size.width - 2)
                XCTAssertFalse(option.isSelected, "Browsing must not select a choice.")
            }
            if mode == "sequence" {
                let custom = card.buttons["opencode.form.own"].firstMatch
                try reveal(custom, named: "something-else")
                custom.tap()
                XCTAssertTrue(editor.waitForExistence(timeout: 8), "Something else must open its editor below the choices.")
                if !keyboard.exists {
                    try reveal(editor, named: "custom-editor")
                    editor.tap()
                }
                XCTAssertTrue(keyboard.waitForExistence(timeout: 8), "The test must exercise the on-screen keyboard.")
                try reveal(editor, named: "custom-editor-with-keyboard", withKeyboard: true)
                editor.typeText("A temporary draft")
                try reveal(options[0], named: "first-choice-from-custom-editor")
            }
            try reveal(options[1], named: "choice-after-preview")
            options[1].tap()
            try reveal(preview, named: "selected-preview")
            try waitForControl(shows(names[1]), named: "selected choice preview")
            XCTAssertTrue(options[1].isSelected)
            XCTAssertEqual(preview.frame.height, size.height, accuracy: 1)
            let next = card.buttons["opencode.form.next"].firstMatch
            try reveal(next, named: "next-after-distinct")
            next.tap()
        }
        if mode == "shared" || mode == "popup" || mode == "sequence" {
            let rows = mode == "sequence" ? try choices("OC_TEST_PREVIEW_SHARED_CHOICES").1 : options
            try waitForControl(preview, named: "one shared preview")
            if mode == "shared" { capture("question-shared-preview") }
            XCTAssertEqual(preview.label, "Open preview")
            try openPreview(body: "Read the fixture artifact.")
            for row in rows { XCTAssertTrue(row.exists && row.isEnabled) }
            try reveal(rows[1], named: "shared-choice-after-preview")
            rows[1].tap()
        } else if mode == "missing" {
            XCTAssertEqual(previews.count, 0, "A missing picture must not replace the choice rows.")
            for row in options { XCTAssertTrue(row.exists && row.isEnabled) }
            try waitForControl(options[1], named: "choice without a preview")
            options[1].tap()
        }
        let submit = card.buttons["opencode.form.submit"].firstMatch
        try reveal(submit, named: "send-review")
        submit.tap()
        XCTAssertTrue(app.buttons["opencode.form.submit"].firstMatch.waitForNonExistence(timeout: 12))
    }

    func testOpenQuestionAcceptsAnAnswerAfterSixTurns() throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_ROTATION_PAIR"] != nil, "Use the standard iPhone stock smoke.")
        let project = try XCTUnwrap(fixture["OC_TEST_ROTATION_PROJECT"])
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_ROTATION_PAIR")
        try waitForControl(app.buttons["conversation.settings"].firstMatch, named: "paired chat")
        if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
        try tap("session." + project)

        let card = app.descendants(matching: .any)["opencode.form"].firstMatch
        let question = card.staticTexts["Which layout should we keep?"].firstMatch
        // The accessible choice includes both the title and its description.
        let answer = card.buttons.matching(NSPredicate(format: "label == %@", "Keep the layout, Keep the current version.")).firstMatch
        let header = app.buttons["conversation.settings"].firstMatch
        let composer = app.buttons["conversation.add"].firstMatch
        let message = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let window = app.windows.firstMatch
        try waitForVisibleFrame(question, named: "open rotation question")
        let portrait = window.frame.size
        XCTAssertGreaterThan(portrait.width, 0)
        XCTAssertGreaterThan(portrait.height, portrait.width)

        let tapOffset = CGVector(dx: 0.75, dy: 0.32)
        var failures: [String] = []
        var finalFrames: [CGRect]?
        func currentFrames() -> [CGRect] {
            [window, question, answer, header, composer, message].map { $0.exists ? $0.frame : .zero }
        }
        for turn in 1...6 {
            let orientation: UIDeviceOrientation = turn.isMultiple(of: 2) ? .portrait : .landscapeLeft
            let expected = orientation.isLandscape ? CGSize(width: portrait.height, height: portrait.width) : portrait
            XCUIDevice.shared.orientation = orientation
            var previous: [CGRect]?
            var samples = 0
            var consecutive = 0
            var measurement = "No accessibility sample."
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let frame = window.frame
                let observed = XCUIDevice.shared.orientation
                let direction = orientation.isLandscape ? observed.isLandscape : observed == .portrait
                let dimensions = abs(frame.width - expected.width) <= 3 && abs(frame.height - expected.height) <= 3
                let hasTitle = question.exists, hasAnswer = answer.exists
                let hasHeader = header.exists, hasComposer = composer.exists, hasMessage = message.exists
                let title = hasTitle ? question.frame : .zero
                let bounds = hasAnswer ? answer.frame : .zero
                let head = hasHeader ? header.frame : .zero
                let add = hasComposer ? composer.frame : .zero
                let field = hasMessage ? message.frame : .zero
                // The idle stock chat has 8 pt below the header control and 5 pt around
                // the composer row. The text field adds 7 pt above its accessibility frame.
                let top = head.maxY + 8
                let bottom = min(add.minY, field.minY - 7) - 5
                let room = CGRect(x: frame.minX, y: top, width: frame.width, height: max(0, bottom - top))
                let point = CGPoint(x: bounds.minX + tapOffset.dx * bounds.width, y: bounds.minY + tapOffset.dy * bounds.height)
                let hasBars = hasHeader && hasComposer && hasMessage && !head.isEmpty && !add.isEmpty && !field.isEmpty
                    && frame.contains(head) && frame.contains(add) && frame.contains(field) && !room.isEmpty
                let titleClear = hasTitle && !title.isEmpty && room.contains(title) && frame.contains(title)
                let answerClear = hasAnswer && !bounds.isEmpty && room.contains(bounds) && frame.contains(point)
                let enabled = hasAnswer && answer.isEnabled
                // AX's default hit point is not the coordinate this test will tap.
                let hittable = hasAnswer && answer.isHittable
                let frames = [frame, title, bounds, head, add, field]
                consecutive = previous == frames ? consecutive + 1 : 1
                previous = frames
                samples += 1
                let stable = consecutive >= 2
                measurement = """
                    orientation requested=\(orientation.rawValue) observed=\(observed.rawValue) matches=\(direction)
                    window=\(frame) expected=\(expected) dimensionsMatch=\(dimensions) samples=\(samples) stableSamples=\(consecutive) stable=\(stable)
                    header exists=\(hasHeader) rect=\(head) composer exists=\(hasComposer) rect=\(add) field exists=\(hasMessage) rect=\(field)
                    barsValid=\(hasBars) readingRoom=\(room) top=\(top) bottom=\(bottom)
                    title exists=\(hasTitle) rect=\(title) clear=\(titleClear)
                    answer exists=\(hasAnswer) enabled=\(enabled) hittable=\(hittable) rect=\(bounds) tap=\(point) clear=\(answerClear)
                    """
                return direction && dimensions && stable && hasBars && titleClear && answerClear && enabled
            }, object: nil)
            let verdict = XCTWaiter.wait(for: [settled], timeout: 12)
            finalFrames = verdict == .completed ? previous : nil
            let report = "Turn \(turn): \(verdict)\n\(measurement)"
            let receipt = XCTAttachment(string: report)
            receipt.name = "question-rotation-turn-\(turn)"
            receipt.lifetime = .keepAlways
            add(receipt)
            print(report)
            if finalFrames == nil {
                capture("question-after-turn-\(turn)")
                failures.append(report)
            }
        }

        // Restore portrait before reporting a failure; XCTest can stop the test body immediately.
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
        if let finalFrames {
            if !answer.exists || !answer.isEnabled || answer.isSelected {
                failures.append("The first answer was missing, disabled, or already selected before the physical tap.")
            } else if currentFrames() != finalFrames {
                failures.append("No physical tap: the title, answer, or chat chrome moved after the final portrait sample.")
            } else {
                answer.coordinate(withNormalizedOffset: tapOffset).tap()
                let next = card.staticTexts["What should happen next?"].firstMatch
                if !next.waitForExistence(timeout: 8) {
                    failures.append("The physical answer tap did not advance to the next question.")
                } else {
                    let back = card.buttons["opencode.form.back"].firstMatch
                    if back.waitForExistence(timeout: 5) && back.isHittable {
                        back.tap()
                        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                            answer.exists && answer.isSelected
                        }, object: nil)
                        if XCTWaiter.wait(for: [selected], timeout: 8) != .completed {
                            failures.append("The physical tap did not select the intended answer.")
                        }
                    } else {
                        failures.append("Could not return to verify the selected answer.")
                    }
                }
            }
        } else {
            failures.append("No physical tap: the final portrait answer position was not safe.")
        }
        if !failures.isEmpty { XCTFail(failures.joined(separator: "\n")) }
    }

    func testDecisionLinksAndCopy() throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        let project = try XCTUnwrap(fixture["OC_TEST_DECISION_PROJECT"])
        if fixture["OC_TEST_WIDE"] != nil { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { if fixture["OC_TEST_WIDE"] != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_DECISION_PAIR")
        try waitForControl(app.buttons["conversation.settings"].firstMatch, named: "paired chat")
        if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
        try tap("session." + project)

        let card = app.descendants(matching: .any)["opencode.form"].firstMatch
        try waitForVisibleFrame(card, named: "decision card")
        capture("decision-before-interaction")
        // The transcript assigns its bubble identifier to the nested controls.
        let copyCode = app.buttons.matching(NSPredicate(format: "label == %@", "Copy code")).firstMatch
        try waitForControl(copyCode, named: "transcript code Copy")
        let copyFrame = copyCode.frame
        let beforeCopy = copyCode.screenshot().pngRepresentation
        copyCode.tap()
        let afterCopy = copyCode.screenshot()
        let copyEvidence = XCTAttachment(screenshot: afterCopy)
        copyEvidence.name = "transcript-code-copied"
        copyEvidence.lifetime = .keepAlways
        add(copyEvidence)
        // Verify the visible state independently of SwiftUI's accessibility-value propagation.
        continueAfterFailure = true
        XCTAssertNotEqual(afterCopy.pngRepresentation, beforeCopy, "Copy must visibly change the icon.")
        XCTAssertEqual(copyCode.label, "Copy code", "Voice Control must be able to repeat the same action.")
        XCTAssertEqual(copyCode.frame, copyFrame, "Feedback must not move or resize the copy target.")
        let reset = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            copyCode.screenshot().pngRepresentation == beforeCopy
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [reset], timeout: 4), .completed)
        continueAfterFailure = false
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        for link in ["https://example.invalid/fixture", "Fixture instructions"] {
            let text = card.links[link].firstMatch
            try waitForControl(text, named: link)
            text.tap()
            XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 8), "The card did not open \(link).")
            app.activate()
            XCTAssertTrue(card.exists, "Following a link must not answer the question.")
        }

        let code = card.staticTexts["Copy QX07 only."].firstMatch
        try waitForControl(code, named: "fixture code")
        code.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.5)).press(forDuration: 1)
        // This is a heading in a multi-question form; SwiftUI propagates its ID into the selector.
        let copy = card.buttons.matching(NSPredicate(format: "label == %@", "Copy")).firstMatch
        try waitForControl(copy, named: "in-place text Copy action")
        capture("decision-text-selected")
        copy.tap()

        let option = card.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Reviewed")).firstMatch
        try waitForControl(option, named: "choice still available")
        XCTAssertEqual(card.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Reviewed")).count, 1)
        let fromChoice = option.coordinate(withNormalizedOffset: CGVector(dx: 0.83, dy: 0.28))
        let acrossChoice = option.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.28))
        fromChoice.press(forDuration: 0.02, thenDragTo: acrossChoice, withVelocity: .fast, thenHoldForDuration: 0)
        let second = card.staticTexts["Second fixture question"].firstMatch
        try waitForVisibleFrame(second, named: "swipe starting on a choice")
        try tap("opencode.form.back")
        try waitForControl(option, named: "choice after returning")
        XCTAssertFalse(option.isSelected, "A swipe must move forward without choosing the answer.")
        let choiceTitle = option.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.26))
        choiceTitle.press(forDuration: 1)
        let selectText = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Select Text")).firstMatch
        try waitForControl(selectText, named: "option selection menu")
        selectText.tap()
        let endSelection = card.buttons["Done Selecting"].firstMatch
        try waitForControl(endSelection, named: "exit option text selection")
        XCTAssertFalse(option.exists, "The choice must not be armed while selecting its text.")
        let sibling = card.buttons["Not reviewed"].firstMatch
        XCTAssertTrue(sibling.exists && !sibling.isEnabled, "A sibling choice must not submit while text is selected.")
        XCTAssertFalse(card.buttons["opencode.form.own"].firstMatch.isEnabled, "Switching to a custom answer must wait too.")
        endSelection.tap()
        try waitForControl(option, named: "choice rearmed after selection")
        option.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.32)).tap()
        try waitForVisibleFrame(second, named: "second question after choosing")
        try tap("opencode.form.back")
        try waitForControl(option, named: "selected choice")
        XCTAssertTrue(option.isSelected, "The single choice button must expose its selected state.")
        XCTAssertEqual(card.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Reviewed")).count, 1)
        try tap("opencode.form.next")
        try waitForVisibleFrame(second, named: "date question")
        second.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).press(forDuration: 1)
        let doneWithDateText = card.buttons.matching(NSPredicate(format: "label == %@", "Done")).firstMatch
        try waitForControl(doneWithDateText, named: "date question's selection")
        let date = card.buttons["opencode.form.date"].firstMatch
        XCTAssertTrue(date.exists && !date.isEnabled, "A date button must not edit the draft during selection.")
        doneWithDateText.tap()
        XCTAssertTrue(date.isEnabled, "The date button should rearm after selecting text.")
        try tap("opencode.form.next")
        try tap("opencode.form.submit")
        XCTAssertTrue(card.waitForNonExistence(timeout: 12), "Tapping the choice must still send it.")

        let webPage = app.links["Fixture web page"].firstMatch
        try waitForControl(webPage, named: "chat web link")
        webPage.tap()
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 8), "The ordinary chat link did not open.")
        app.activate()
        let artifact = app.links["Fixture artifact"].firstMatch
        try waitForControl(artifact, named: "chat artifact link")
        artifact.tap()
        try waitForVisibleFrame(app.buttons["artifacts.detail.close"].firstMatch, named: "linked artifact")
        capture("decision-chat-artifact-open")
    }

    /// Whatever happens in the conversation, an open menu keeps every item and emoji where the finger expects it.
    func testOpenMessageMenuStaysAsItWas() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_MENU_PAIR"] != nil, "Use the isolated --message-menu fixture.")
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let control = try XCTUnwrap(fixture["OC_TEST_MENU_CONTROL"].flatMap(URL.init))
        @discardableResult func cause(_ command: String) async throws -> String {
            let (data, response) = try await URLSession.shared.data(from: control.appending(path: command))
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "\(command): \(text)")
            return text
        }
        func message(_ words: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", String(words.prefix(60)))).firstMatch
        }
        /// A new reply at the end of a conversation that has come to rest.
        func reply() async throws -> XCUIElement {
            try await cause("calm")
            let end = app.buttons["conversation.latest"].firstMatch
            if end.exists, end.isHittable { end.tap() }
            return message(try await cause("ask"))
        }

        try launchAndPair("OC_TEST_MENU_PAIR", verifyDisplayedAddress: true)
        if orientation != nil { checkSidebarOrder() }
        _ = try await reply()
        let emoji = ["👍", "👎", "❤️", "😂"] + (UIDevice.current.userInterfaceIdiom == .pad ? [] : ["🎉"])
        try await assertMenu("reply", of: reply(), has: ["Reply", "Copy text", "Select text", "Share"] + emoji + ["More emoji"])
        try assertMenu("own", of: message("What about the orchard"), has: ["Reply", "Edit", "Copy text", "Select text", "Share"])
        // This text is complete, but its reply goes on: a tool still runs.
        try await cause("calm")
        try await assertMenu("tool running", of: message(cause("look")), has: ["Reply", "Copy text", "Select text", "Share"] + emoji + ["More emoji"])
        try await assertMenuStays("quiet", of: reply())
        // Text streams in, and tasks and other channels work, finish and answer here.
        _ = try await reply()
        try await assertMenuStays("working", of: reply(), for: 30) {
            try await cause("report")
            try await cause("write")
            try await cause("busy")
        }
        try await assertMenuStays("reaction elsewhere", of: reply()) { try await cause("react") }

        for emoji in ["👍", "🎉"] {
            let held = try await reply()
            try openMenu(of: held, named: emoji)
            try await cause("report")
            try await cause("write")
            if emoji == "👍" { try await cause("busy") }
            try await Task.sleep(for: .seconds(3))
            if emoji == "🎉" {
                app.buttons["More emoji"].firstMatch.tap()
                try tap("message.react.🎉")
            } else {
                app.buttons[emoji].firstMatch.tap()
            }
            let mine = app.buttons["You reacted " + emoji].firstMatch
            XCTAssertTrue(mine.waitForExistence(timeout: 3), "The reaction shows at once.")
            try await cause("reacted")
            try await cause("calm")
            XCTAssertTrue(mine.exists, "The reaction stays.")
            XCTAssertLessThan(abs(mine.frame.midY - held.frame.maxY), 45, "The reaction belongs to the message that was held.")
            capture("menu reaction " + emoji)
        }

        let field = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let copied = try await reply()
        let words = copied.label
        try openMenu(of: copied, named: "copy")
        try await cause("busy")
        try await Task.sleep(for: .seconds(2))
        app.buttons["message.copy"].firstMatch.tap()
        try await cause("calm")
        try tap("conversation.composer")
        field.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(field.value as? String, words)
        // The keyboard is open now.
        try await assertMenuStays("typing", of: reply()) { try await cause("busy") }
        XCTAssertEqual(field.value as? String, words)

        let quoted = try await reply()
        let quote = quoted.label
        try openMenu(of: quoted, named: "reply")
        app.buttons["message.reply"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["conversation.quote"].firstMatch.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", String(quote.prefix(40)))).firstMatch.waitForExistence(timeout: 5))
        try tap("conversation.quote.remove")

        // The reply that is held ends itself.
        try await cause("calm")
        try await cause("report")
        let lines = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND NOT label CONTAINS %@", "Report line 3 ", "Report line 4 "))
        XCTAssertTrue(lines.firstMatch.waitForExistence(timeout: 30))
        try await assertMenuStays("held reply ends", of: lines.firstMatch, reacts: false) {
            try await cause("write")
            try await cause("finish")
        }
    }

    func testOpenedInternalMessageMenuTargetsOneMessage() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_MENU_PAIR"] != nil, "Use the isolated --message-menu internal fixture.")
        continueAfterFailure = false
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let control = try XCTUnwrap(fixture["OC_TEST_MENU_CONTROL"].flatMap(URL.init))
        @discardableResult func cause(_ command: String) async throws -> String {
            let (data, response) = try await URLSession.shared.data(from: control.appending(path: command))
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "\(command): \(text)")
            return text
        }
        func message(_ text: String) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", String(text.prefix(60)))).firstMatch
        }
        /// A clipped control can fail XCTest's hittability check before it is scrolled into view.
        func bringToTop(_ element: XCUIElement) {
            let window = app.frame
            for _ in 0..<6 {
                let frame = element.exists ? element.frame : .null
                if !frame.isNull, !frame.isEmpty, frame.minY >= window.minY + 4,
                   window.contains(CGPoint(x: frame.midX, y: frame.midY)) { return }
                let below = !frame.isNull && frame.midY > window.midY
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: below ? 0.72 : 0.36))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: below ? 0.36 : 0.72))
                from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
        }
        /// Sends the quoted draft and returns the sent bubble.
        func sendQuoted(_ words: String) async throws -> XCUIElement {
            try tap("conversation.composer")
            let field = app.descendants(matching: .any)["conversation.composer"].firstMatch
            field.typeText(words)
            try await Task.sleep(for: .milliseconds(350))
            let send = app.descendants(matching: .any)["conversation.send"].firstMatch
            try waitForControl(send, named: "conversation.send")
            for _ in 0..<10 where !send.isEnabled { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertTrue(send.isEnabled, "Send is enabled after typing the quoted reply.")
            send.tap()
            let sent = app.staticTexts[words].firstMatch
            if !sent.waitForExistence(timeout: 4) {
                capture("quoted send retry")
                if send.exists, send.isHittable { send.tap() }
            }
            XCTAssertTrue(sent.waitForExistence(timeout: 6), "The quoted reply is sent.")
            return sent
        }
        func tapQuote(for words: String, named name: String) throws {
            let labeled = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                           "message.quote.", String(words.prefix(40)))).firstMatch
            if labeled.waitForExistence(timeout: 4) {
                try waitForControl(labeled, named: name)
                labeled.tap()
                return
            }
            let all = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "message.quote.")).allElementsBoundByIndex
            let quote = try XCTUnwrap(all.max { $0.frame.maxY < $1.frame.maxY }, "Missing quote button " + name)
            try waitForControl(quote, named: name)
            quote.tap()
        }
        let short = "Review note: the blue route is ready."
        let labels = ["Reply", "Copy text", "Select text", "Share"] + ["👍", "👎", "❤️", "😂"]
            + (UIDevice.current.userInterfaceIdiom == .pad ? [] : ["🎉"]) + ["More emoji"]
        try launchAndPair("OC_TEST_MENU_PAIR", verifyDisplayedAddress: true)
        let first = try await cause("handoffs")
        let group = app.buttons["message.agent." + first].firstMatch
        try waitForControl(group, named: "quiet group")
        group.tap()
        let held = message(short)
        XCTAssertTrue(message("Review note: the green route needs another pass.").waitForExistence(timeout: 5))
        try assertMenu("short internal message", of: held, has: labels)
        try openMenu(of: held, named: "internal Reply")
        try tap("message.reply")
        XCTAssertTrue(app.descendants(matching: .any)["conversation.quote"].firstMatch.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", short)).firstMatch.waitForExistence(timeout: 5))
        try tap("conversation.quote.remove")
        try openMenu(of: held, named: "internal Select text")
        try tap("message.select-text")
        let selection = app.textViews["message.selection.text"].firstMatch
        XCTAssertTrue(selection.waitForExistence(timeout: 5))
        XCTAssertEqual(selection.value as? String, short)
        try tap("message.selection.copy")
        try await cause("check_selection")
        if UIDevice.current.userInterfaceIdiom == .phone {
            try openMenu(of: held, named: "internal Select text preview")
            try tap("message.select-text")
            let selecting = app.textViews["message.selection.text"].firstMatch
            XCTAssertTrue(selecting.waitForExistence(timeout: 5))
            selecting.press(forDuration: 0.9)
            capture("select text while selecting")
            let preview = app.descendants(matching: .any)["message.menu.preview"].firstMatch
            if preview.waitForExistence(timeout: 1) { capture("select text preview") }
            XCTAssertFalse(preview.exists, "Selecting text must not show the message menu’s empty preview.")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
            let done = app.buttons["message.selection.done"].firstMatch
            if done.exists, done.isHittable { done.tap() }
            XCTAssertTrue(selecting.waitForNonExistence(timeout: 5), "The selection closes after checking its long-press menu.")
        }
        try openMenu(of: held, named: "internal Copy text")
        try tap("message.copy")
        try openMenu(of: held, named: "internal reaction")
        try await Task.sleep(for: .seconds(1))
        let position = menuItems()
        try await cause("report")
        try await cause("write")
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(menuItems(), position, "A streaming reply must not move or replace another message’s menu.")
        capture("internal menu during streaming")
        try tap("👍")
        let pill = app.buttons["You reacted 👍"].firstMatch
        try await cause("check_internal")
        try await cause("calm")
        bringToTop(group)
        try waitForControl(group, named: "group with the saved reaction")
        try waitForControl(pill, named: "saved reaction")
        XCTAssertLessThan(abs(pill.frame.midY - held.frame.maxY), 55, "The pill belongs to the pressed text, not the adjacent update.")
        try waitForControl(group, named: "open group before closing the chat")
        group.tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 5))
        app.terminate()
        app.launchArguments = []
        app.launch()
        _ = app.descendants(matching: .any)["conversation.composer"].firstMatch.waitForExistence(timeout: 20)
        bringToTop(group)
        try waitForControl(group, named: "quiet group after reopening the chat", timeout: 20)
        group.tap()
        XCTAssertTrue(pill.waitForExistence(timeout: 5))
        pill.tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 8))
        let long = try await cause("long_internal")
        let latest = app.buttons["conversation.latest"].firstMatch
        if latest.exists, latest.isHittable { latest.tap() }
        let longMessage = message("Review note: section")
        if !longMessage.waitForExistence(timeout: 3) {
            let longGroup = app.buttons["message.agent." + long].firstMatch
            try waitForControl(longGroup, named: "long internal message disclosure")
            longGroup.tap()
        }
        XCTAssertTrue(longMessage.waitForExistence(timeout: 5), "The very long internal message is open.")
        try assertMenu("very long internal message", of: longMessage, has: labels)
        let ordinary = try await cause("long")
        if latest.exists, latest.isHittable { latest.tap() }
        try assertMenu("very long ordinary reply", of: message(ordinary), has: labels)

        // A quote reopens and shows the exact internal update it answers, even after it was folded again.
        let syntheticText = "Background note: the orchard sensor is dry."
        let synthetic = try await cause("synthetic_update")
        let syntheticGroup = app.buttons["message.agent." + synthetic].firstMatch
        bringToTop(syntheticGroup)
        try waitForControl(syntheticGroup, named: "synthetic background update disclosure")
        syntheticGroup.tap()
        let background = app.staticTexts[syntheticText].firstMatch
        XCTAssertTrue(background.waitForExistence(timeout: 5), "The synthetic background update opens.")
        try openMenu(of: background, named: "synthetic background update")
        try tap("message.reply")
        XCTAssertTrue(app.descendants(matching: .any)["conversation.quote"].firstMatch.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", String(syntheticText.prefix(40)))).firstMatch
            .waitForExistence(timeout: 5))
        bringToTop(syntheticGroup)
        try waitForControl(syntheticGroup, named: "synthetic disclosure before closing")
        let openSynthetic = app.staticTexts.matching(NSPredicate(format: "label == %@", syntheticText)).count
        syntheticGroup.tap()
        let foldedSynthetic = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts.matching(NSPredicate(format: "label == %@", syntheticText)).count < openSynthetic
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [foldedSynthetic], timeout: 5), .completed,
                       "The quoted update is folded before tapping its quote.")
        _ = try await sendQuoted("Checking the update.")
        try tapQuote(for: syntheticText, named: "quote of the synthetic background update")
        try waitForVisibleFrame(background, named: "quoted synthetic update", timeout: 8)
        capture("quoted synthetic update")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Tapping a folded update’s quote must not report it unavailable.")

        let noteText = "The lantern needs a fresh wick."
        let noteGroupID = try await cause("coordinator_note")
        let noteGroup = app.buttons["message.agent." + noteGroupID].firstMatch
        bringToTop(noteGroup)
        try waitForControl(noteGroup, named: "coordinator note disclosure")
        noteGroup.tap()
        let note = app.staticTexts[noteText].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5), "The coordinator note opens.")
        try openMenu(of: note, named: "coordinator note")
        try tap("message.reply")
        XCTAssertTrue(app.descendants(matching: .any)["conversation.quote"].firstMatch.staticTexts
            .containing(NSPredicate(format: "label CONTAINS %@", String(noteText.prefix(40)))).firstMatch
            .waitForExistence(timeout: 5))
        try tap("conversation.quote.remove")
        bringToTop(noteGroup)
        try waitForControl(noteGroup, named: "coordinator note disclosure before closing")
        let openNote = app.staticTexts.matching(NSPredicate(format: "label == %@", noteText)).count
        noteGroup.tap()
        let foldedNote = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.staticTexts.matching(NSPredicate(format: "label == %@", noteText)).count < openNote
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [foldedNote], timeout: 5), .completed,
                       "The quoted note is folded before tapping its quote.")
        _ = try await cause("note_quote_reply")
        if latest.exists, latest.isHittable { latest.tap() }
        try tapQuote(for: noteText, named: "quote of the coordinator note")
        try waitForVisibleFrame(note, named: "quoted coordinator note", timeout: 8)
        capture("quoted coordinator note")
        XCTAssertFalse(app.alerts.firstMatch.exists, "Tapping a coordinator note’s quote must reveal the note.")
    }

    /// The list scrolls under the floating buttons and fades there, at the top and the bottom, in light and dark.
    func testSidebarRowsScrollUnderButtonsAndFade() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_SIDEBAR_PAIR"] != nil, "Use the isolated --sidebar-edge fixture.")
        continueAfterFailure = true
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let light = ["-unbound.appearance", "<integer>1</integer>"]
        let dark = ["-unbound.appearance", "<integer>2</integer>"]

        func check(_ appearance: String) throws {
            let row = app.buttons["sidebar.everything"].firstMatch
            let toggle = app.buttons["conversation.sidebar"].firstMatch
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in row.exists || toggle.exists }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed, "\(appearance): the paired workspace loads.")
            if !row.exists { _ = row.waitForExistence(timeout: 3) }
            if !row.exists { try tap("conversation.sidebar", timeout: 20) }
            XCTAssertTrue(row.waitForExistence(timeout: 20), "\(appearance): the channel list shows.")
            let search = app.buttons["sidebar.search"].firstMatch
            let new = app.buttons["sidebar.new"].firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 10) && new.exists, "\(appearance): the header buttons show.")
            let controlsBottom = max(search.frame.maxY, new.frame.maxY)
            let window = layoutWindow.frame
            guard let list = app.scrollViews.allElementsBoundByIndex.filter({ view in
                let frame = view.frame
                return view.exists && frame.width > 100 && frame.contains(CGPoint(x: row.frame.midX, y: row.frame.midY))
            }).min(by: { $0.frame.width < $1.frame.width }) else {
                capture("sidebar missing list " + appearance)
                XCTFail("\(appearance): the sidebar scroll view is missing.")
                throw Failure.missing
            }
            capture("sidebar top " + appearance)
            XCTAssertGreaterThanOrEqual(row.frame.minY, controlsBottom - 0.5,
                                        "\(appearance): the first row rests fully below the buttons.")
            XCTAssertLessThanOrEqual(list.frame.minY, min(search.frame.minY, new.frame.minY) + 1,
                                     "\(appearance): the list extends under the top buttons instead of clipping below them.")
            let up = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
            up.press(forDuration: 0.05, thenDragTo: up.withOffset(CGVector(dx: 0, dy: -160)),
                     withVelocity: .slow, thenHoldForDuration: 0.15)
            Thread.sleep(forTimeInterval: 0.5)
            capture("sidebar scrolled " + appearance)
            try tapVisibleButton("sidebar.search")
            XCTAssertTrue(app.textFields["sidebar.filter"].firstMatch.waitForExistence(timeout: 8),
                          "\(appearance): Search opens by tapping its button while the list is scrolled.")
            try tapVisibleButton("sidebar.search.cancel")
            XCTAssertTrue(app.textFields["sidebar.filter"].firstMatch.waitForNonExistence(timeout: 8),
                          "\(appearance): Cancel closes search over the scrolled list.")
            XCTAssertTrue(new.waitForExistence(timeout: 8), "\(appearance): the header buttons stay available.")

            let places = app.buttons["sidebar.make"].firstMatch
            let last = app.buttons["sidebar.new-project"].firstMatch
            for _ in 0..<10 {
                let bottomLimit = places.exists ? places.frame.minY : window.maxY
                if last.exists, last.frame.midY > controlsBottom, last.frame.maxY <= bottomLimit + 1 { break }
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -min(300, list.frame.height * 0.6))),
                           withVelocity: .slow, thenHoldForDuration: 0.1)
                Thread.sleep(forTimeInterval: 0.35)
            }
            capture("sidebar bottom " + appearance)
            let bottomLimit = places.exists ? places.frame.minY : window.maxY
            XCTAssertTrue(last.exists && last.frame.maxY <= bottomLimit + 1,
                          "\(appearance): the last row can be reached above the bottom edge or bar.")
            if places.exists {
                XCTAssertGreaterThanOrEqual(list.frame.maxY, places.frame.maxY - 1,
                                            "\(appearance): the list runs under the bottom bar instead of clipping above it.")
            }
        }

        try launchAndPair("OC_TEST_SIDEBAR_PAIR", arguments: light, verifyDisplayedAddress: true)
        try check("light")
        app.terminate()
        app.launchArguments = dark
        app.launch()
        if ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" { try requireUnfoldedDuo() }
        try check("dark")
    }

    /// One tap on the sidebar button hides the sidebar, the chat's button shows it again, holding still opens its menu,
    /// Archived is a row at the end of the list, and Settings and Servers remain through the account button.
    func testSidebarCloseHidesAndFindsArchived() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_SIDEBAR_PAIR"] != nil, "Use the isolated --sidebar-edge fixture.")
        continueAfterFailure = true
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let light = ["-unbound.appearance", "<integer>1</integer>"]
        let dark = ["-unbound.appearance", "<integer>2</integer>"]

        func check(_ appearance: String) throws {
            let row = app.buttons["sidebar.everything"].firstMatch
            let toggle = app.buttons["conversation.sidebar"].firstMatch
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in row.exists || toggle.exists }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed, "\(appearance): the paired workspace loads.")
            if !row.exists { _ = row.waitForExistence(timeout: 3) }
            if !row.exists { try tap("conversation.sidebar", timeout: 20) }
            XCTAssertTrue(row.waitForExistence(timeout: 20), "\(appearance): the channel list shows.")

            let hide = app.buttons["sidebar.close"].firstMatch
            XCTAssertTrue(hide.waitForExistence(timeout: 10), "\(appearance): the hide button shows.")
            XCTAssertEqual(hide.label, "Hide sidebar", "\(appearance): the sidebar button is Hide sidebar.")
            let window = layoutWindow.frame
            guard let list = app.scrollViews.allElementsBoundByIndex.filter({ view in
                let frame = view.frame
                return view.exists && frame.width > 100 && frame.contains(CGPoint(x: row.frame.midX, y: row.frame.midY))
            }).min(by: { $0.frame.width < $1.frame.width }) else {
                capture("sidebar missing list " + appearance)
                XCTFail("\(appearance): the sidebar scroll view is missing.")
                throw Failure.missing
            }

            let archived = app.buttons["sidebar.archive.row"].firstMatch
            for _ in 0..<10 {
                if archived.exists, archived.frame.midY > hide.frame.maxY, archived.frame.maxY <= window.maxY + 1 { break }
                let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
                from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -min(300, list.frame.height * 0.6))),
                           withVelocity: .slow, thenHoldForDuration: 0.1)
                Thread.sleep(forTimeInterval: 0.35)
            }
            XCTAssertTrue(archived.exists && archived.frame.height > 0 && archived.frame.maxY <= window.maxY + 1,
                          "\(appearance): Archived sits at the end of the list.")
            capture("sidebar archived row " + appearance)

            archived.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let back = app.buttons["Back to channels"].firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 10), "\(appearance): Archived leads to the archived list.")
            capture("sidebar archived list " + appearance)
            back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(back.waitForNonExistence(timeout: 10), "\(appearance): Back to channels returns to the list.")

            let hideAgain = app.buttons["sidebar.close"].firstMatch
            XCTAssertTrue(hideAgain.waitForExistence(timeout: 8), "\(appearance): the hide button returns.")
            hideAgain.press(forDuration: 1.0)
            let settingsItem = app.buttons["sidebar.account"].firstMatch
            let serversItem = app.buttons["Servers"].firstMatch
            let archivedItem = app.buttons["sidebar.archive"].firstMatch
            let menuShown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in settingsItem.exists && archivedItem.exists }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [menuShown], timeout: 8), .completed, "\(appearance): holding Hide sidebar opens its menu.")
            XCTAssertTrue(serversItem.exists, "\(appearance): Servers stays in the held menu.")
            capture("sidebar held menu " + appearance)
            archivedItem.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(back.waitForExistence(timeout: 10), "\(appearance): Archived in the held menu opens the archived list.")
            back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(back.waitForNonExistence(timeout: 10), "\(appearance): the archived list closes again.")

            let hideButton = app.buttons["sidebar.close"].firstMatch
            try waitForVisibleFrame(hideButton, named: "Hide sidebar", timeout: 8)
            hideButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 8), "\(appearance): one tap hides the sidebar.")
            XCTAssertTrue(toggle.waitForExistence(timeout: 8), "\(appearance): the menu button that shows the sidebar appears.")
            capture("sidebar hidden " + appearance)
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(app.buttons["sidebar.close"].firstMatch.waitForExistence(timeout: 10),
                          "\(appearance): the menu button shows the sidebar again.")

            app.buttons["sidebar.close"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(row.waitForNonExistence(timeout: 8), "\(appearance): the sidebar hides again for the account check.")
            try tapVisibleButton("conversation.settings", timeout: 15)
            let settingsSearch = app.textFields["settings.search"].firstMatch
            XCTAssertTrue(settingsSearch.waitForExistence(timeout: 15), "\(appearance): the account button opens Settings.")
            settingsSearch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { settingsSearch.tap() }
            settingsSearch.typeText("Server")
            let serverRow = app.buttons["settings.server"].firstMatch
            let serverShown = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard serverRow.exists else { return false }
                let frame = serverRow.frame
                let window = self.layoutWindow.frame
                return !frame.isEmpty && frame.width > 0 && frame.minY >= window.minY && frame.maxY <= window.maxY
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [serverShown], timeout: 8), .completed,
                           "\(appearance): the Server row is one step inside Settings.")
            capture("sidebar account settings " + appearance)
            serverRow.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
            XCTAssertTrue(app.buttons["settings.server.list"].firstMatch.waitForExistence(timeout: 8),
                          "\(appearance): the Server page opens from Settings.")
            app.buttons["settings.server.list"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
            XCTAssertTrue(app.navigationBars["Servers"].firstMatch.waitForExistence(timeout: 8),
                          "\(appearance): Servers opens one clear step inside Settings.")
            capture("sidebar account servers " + appearance)
        }

        try launchAndPair("OC_TEST_SIDEBAR_PAIR", arguments: light, verifyDisplayedAddress: true)
        try check("light")
        app.terminate()
        app.launchArguments = dark
        app.launch()
        if ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" { try requireUnfoldedDuo() }
        try check("dark")
    }

    /// Every emoji behind the plus can be reached where there is little room, and one tap is enough while the chat works.
    func testEmojiGridScrollsAndTakesOneTap() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_MENU_PAIR"] != nil, "Use the isolated --message-menu emoji fixture.")
        continueAfterFailure = false
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let control = try XCTUnwrap(fixture["OC_TEST_MENU_CONTROL"].flatMap(URL.init))
        @discardableResult func cause(_ command: String) async throws -> String {
            let (data, response) = try await URLSession.shared.data(from: control.appending(path: command))
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "\(command): \(text)")
            return text
        }
        try launchAndPair("OC_TEST_MENU_PAIR", verifyDisplayedAddress: true)
        print("EMOJI window", app.windows.firstMatch.frame)
        try await cause("ask")
        for typing in [false, true] {
            // Little room is left beside a message taller than the screen, and above the keyboard.
            let words = try await cause(typing ? "ask" : "long")
            if typing { try tap("conversation.composer") }
            let held = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", String(words.prefix(60)))).firstMatch
            let name = typing ? "typing" : "long message", choice = typing ? "😴" : "☕️"
            try openMenu(of: held, named: name)
            app.buttons["More emoji"].firstMatch.tap()
            XCTAssertTrue(app.buttons["message.copy"].firstMatch.waitForNonExistence(timeout: 5))
            let first = app.buttons["message.react.👍"].firstMatch, last = app.buttons["message.react." + choice].firstMatch
            XCTAssertTrue(first.waitForExistence(timeout: 5), "\(name): the grid opens.")
            capture("emoji grid " + name)
            // Text streams in, and tasks and other channels work, while the owner looks for one.
            try await cause("report")
            try await cause("write")
            try await cause("busy")
            try await Task.sleep(for: .seconds(8))
            XCTAssertTrue(first.exists, "\(name): the grid stays open.")
            print("EMOJI", name, "first", first.frame, "last", last.exists ? "\(last.frame)" : "none", "reachable", last.exists && last.isHittable)
            if !(last.exists && last.isHittable) {
                // From the lowest row that shows, as a finger would.
                let row = try XCTUnwrap(["✅", "🙏", "👍"].map { app.buttons["message.react." + $0].firstMatch }.first { $0.exists && $0.isHittable })
                let finger = row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                finger.press(forDuration: 0.05, thenDragTo: finger.withOffset(CGVector(dx: 0, dy: -200)))
            }
            capture("emoji grid scrolled " + name)
            XCTAssertTrue(last.exists && last.isHittable, "\(name): an emoji in the last row can be reached.")
            last.tap()
            let mine = app.buttons["You reacted " + choice].firstMatch
            XCTAssertTrue(mine.waitForExistence(timeout: 2), "\(name): one tap puts it on the message at once.")
            try await cause("reacted")
            try await cause("calm")
            XCTAssertTrue(mine.exists, "\(name): it stays.")
            capture("emoji grid reacted " + name)
        }
    }

    /// A long message fills the screen. Every emoji in the full grid still shows whole in light and dark, with no column cut.
    func testEmojiGridShowsEveryEmojiOnALongMessage() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_MENU_PAIR"] != nil, "Use the isolated --message-menu emoji fixture.")
        continueAfterFailure = false
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let words = try XCTUnwrap(fixture["OC_TEST_LONG_WORDS"])
        let choices = ["👍", "👎", "❤️", "😂", "🎉", "👀", "🙏", "🔥", "👏", "🤔", "😮", "😢",
                       "✅", "❌", "💯", "🚀", "😍", "😅", "🙌", "💡", "👌", "🤯", "😴", "☕️"]
        let light = ["-unbound.appearance", "<integer>1</integer>"]
        let dark = ["-unbound.appearance", "<integer>2</integer>"]

        func check(_ appearance: String) throws {
            let held = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", String(words.prefix(60)))).firstMatch
            XCTAssertTrue(held.waitForExistence(timeout: 20), "\(appearance): the long message shows.")
            if ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" {
                // The wide phone gives the chat every column, as the owner reads it.
                let sidebar = app.buttons["sidebar.everything"].firstMatch
                if sidebar.exists {
                    try tapVisibleButton("sidebar.close", timeout: 8)
                    XCTAssertTrue(sidebar.waitForNonExistence(timeout: 6), "\(appearance): the sidebar hides.")
                }
                // Both ends of the reply sit off screen, so there is no room above or below its bubble.
                let start = layoutWindow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.40))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 200)),
                            withVelocity: .slow, thenHoldForDuration: 0.1)
                Thread.sleep(forTimeInterval: 0.6)
            }
            try openMenu(of: held, named: "long \(appearance)")
            app.buttons["More emoji"].firstMatch.tap()
            XCTAssertTrue(app.buttons["message.react.👍"].firstMatch.waitForExistence(timeout: 5), "\(appearance): the grid opens.")
            let window = layoutWindow.frame
            capture("emoji grid long " + appearance)
            // Moving only up and down must reach every emoji; a column cut sideways never becomes tappable.
            var reached = Set<String>()
            for _ in 0..<12 {
                for emoji in choices {
                    let button = app.buttons["message.react." + emoji].firstMatch
                    guard button.exists else { continue }
                    let frame = button.frame
                    guard !frame.isEmpty, frame.midY > window.minY, frame.midY < window.maxY else { continue }
                    XCTAssertGreaterThanOrEqual(frame.width, 40, "\(appearance): \(emoji) is whole, not cut off: \(frame).")
                    XCTAssertGreaterThanOrEqual(frame.minX, window.minX - 0.5, "\(appearance): \(emoji) starts inside the screen: \(frame).")
                    XCTAssertLessThanOrEqual(frame.maxX, window.maxX + 0.5, "\(appearance): \(emoji) ends inside the screen: \(frame).")
                    if button.isHittable { reached.insert(emoji) }
                }
                if reached.count == choices.count { break }
                let anchor = choices.compactMap { name -> XCUIElement? in
                    let button = app.buttons["message.react." + name].firstMatch
                    return button.exists && button.isHittable ? button : nil
                }.max { $0.frame.midY < $1.frame.midY }
                guard let anchor else { break }
                let from = anchor.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let to = from.withOffset(CGVector(dx: 0, dy: -min(160, window.height * 0.25)))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
                Thread.sleep(forTimeInterval: 0.4)
            }
            XCTAssertEqual(reached, Set(choices), "\(appearance): every emoji can be tapped and no column is cut off.")
        }

        try launchAndPair("OC_TEST_MENU_PAIR", arguments: light, verifyDisplayedAddress: true)
        try check("light")
        app.terminate()
        app.launchArguments = dark
        app.launch()
        if ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" { try requireUnfoldedDuo() }
        try check("dark")
    }

    /// The short Undo restores the original, and the conversation can still restore it after the notice is gone.
    func testDeleteAndUndoSettledMessage() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_DELETE_PAIR"] != nil, "Use the isolated message deletion fixture.")
        continueAfterFailure = false
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_DELETE_PAIR", verifyDisplayedAddress: true)
        let reply = app.staticTexts["The fence is red."].firstMatch
        try waitForControl(reply, named: "settled reply", timeout: 20)
        try openMenu(of: reply, named: "delete")
        let delete = app.buttons["message.delete"].firstMatch
        try waitForControl(delete, named: "Delete at the end of the menu")
        XCTAssertTrue(menuItems().last?.hasPrefix("Delete ") == true)
        XCTAssertGreaterThan(delete.frame.minY, app.buttons["message.share"].firstMatch.frame.minY)
        capture("message-delete-menu")
        delete.tap()
        let undo = app.buttons["message.delete.undo"].firstMatch
        XCTAssertTrue(undo.waitForExistence(timeout: 10))
        XCTAssertFalse(reply.exists)
        XCTAssertTrue(app.staticTexts["What color is the fence?"].firstMatch.exists)
        capture("message-delete-undo")
        undo.tap()
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        XCTAssertFalse(undo.exists)
        capture("message-delete-restored")

        if let control = fixture["OC_TEST_DELETE_SCROLL_CONTROL"].flatMap(URL.init) {
            try await checkDeletionKeepsReadingAndFollowing(control, tail: reply)
            return
        }

        try openMenu(of: reply, named: "delete again for later recovery")
        try waitForControl(delete, named: "Delete the restored reply")
        delete.tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 10))
        XCTAssertFalse(reply.exists)
        XCTAssertTrue(undo.waitForNonExistence(timeout: 15), "The transient Undo should go away.")
        try tap("conversation.project")
        let restore = app.buttons["channel.settings.restoreMessage"].firstMatch
        try waitForControl(restore, named: "Restore deleted message")
        XCTAssertEqual(restore.label, "Restore deleted message")
        capture("message-delete-recovery")
        restore.tap()
        XCTAssertTrue(restore.waitForNonExistence(timeout: 10))
    }

    private func checkDeletionKeepsReadingAndFollowing(_ control: URL, tail: XCUIElement) async throws {
        let above = app.staticTexts["Fence checkpoint 03"].firstMatch
        let anchor = app.staticTexts["Fence checkpoint 07"].firstMatch
        let latest = app.buttons["conversation.latest"].firstMatch
        let header = app.buttons["conversation.project"].firstMatch
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        func inReadingArea(_ row: XCUIElement) -> Bool {
            row.exists && row.frame.minY > header.frame.maxY && row.frame.maxY < composer.frame.minY
        }
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.34))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.61))
        for _ in 0..<10 where !inReadingArea(anchor) {
            from.press(forDuration: 0.06, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertTrue(inReadingArea(anchor), "The reader must be inside the older part of a long transcript.")
        XCTAssertTrue(above.exists && above.frame.maxY < header.frame.maxY, "The deleted turn must be above the reading area.")
        XCTAssertFalse(inReadingArea(tail), "The reader must actually leave the tail.")
        try waitForVisibleFrame(latest, named: "Latest away from tail")
        let before = anchor.frame.minY
        capture("message-delete-reading-before")

        func cause(_ action: String) async throws {
            let (_, response) = try await URLSession.shared.data(from: control.appending(path: action))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, action)
        }
        try await cause("delete-above")
        XCTAssertTrue(above.waitForNonExistence(timeout: 10), "The other client's deletion must reach the chat.")
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertTrue(inReadingArea(anchor), "The same reading line must still be visible.")
        print("Message delete reading line: \(before) -> \(anchor.frame.minY) pt")
        XCTAssertEqual(anchor.frame.minY, before, accuracy: 3, "An offscreen removal must not move the same reading line.")
        XCTAssertFalse(inReadingArea(tail))
        capture("message-delete-reading-after")

        try tapVisibleButton("conversation.latest")
        XCTAssertTrue(latest.waitForNonExistence(timeout: 8))
        XCTAssertTrue(inReadingArea(tail), "Latest must return to the real tail before the new reply.")
        try await cause("ask")
        let next = app.staticTexts["The new fence reply is visible."].firstMatch
        let follows = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in inReadingArea(next) }, object: nil)
        let arrival = await XCTWaiter.fulfillment(of: [follows], timeout: 16)
        XCTAssertEqual(arrival, .completed,
                       "A new reply must enter the reading area without another gesture.")
        XCTAssertFalse(latest.exists)
        capture("message-delete-followed-reply")
    }

    /// The owner corrects a sent message. Their draft comes back, and the corrected words replace the original.
    func testEditSentMessage() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_EDIT_PAIR"] != nil, "Use the isolated --edit-message fixture.")
        continueAfterFailure = false
        let orientation = fixture["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        // The app's own setting, because a simulator doesn't always follow a change of its appearance.
        let light = ["-unbound.appearance", "<integer>1</integer>"], dark = ["-unbound.appearance", "<integer>2</integer>"]
        let words = try XCTUnwrap(fixture["OC_TEST_EDIT_WORDS"])
        try launchAndPair("OC_TEST_EDIT_PAIR", arguments: light, verifyDisplayedAddress: true)
        let field = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let line = app.descendants(matching: .any)["conversation.edit"].firstMatch
        let marks = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "message.edited."))
        let mark = marks.firstMatch
        let original = app.staticTexts.matching(NSPredicate(format: "label == %@", words)).firstMatch
        try waitForControl(original, named: "original", timeout: 20)

        func edit() throws {
            // It can still be sliding in after the first words were typed.
            if app.keyboards.firstMatch.waitForExistence(timeout: 5) {
                // On iPad the keyboard leaves room for the reply only. A tap on the chat closes it.
                app.staticTexts["The fence is red."].firstMatch.tap()
                XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
            }
            try openMenu(of: original, named: "edit")
            app.buttons["message.edit"].firstMatch.tap()
            XCTAssertTrue(line.waitForExistence(timeout: 10))
            let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", words), object: field)
            XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 5), .completed, "\(field.value ?? "")")
        }

        try tap("conversation.composer")
        field.typeText("Half a thought")
        XCTAssertEqual(field.value as? String, "Half a thought")
        try edit()
        capture("editing light")
        try tap("conversation.edit.cancel")
        XCTAssertTrue(line.waitForNonExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "Half a thought")
        XCTAssertFalse(mark.exists)

        try edit()
        field.typeText(" And the gate.")
        XCTAssertEqual(field.value as? String, words + " And the gate.")
        // The edit is still there after the app was closed, and so is the draft behind it.
        XCUIDevice.shared.press(.home)
        _ = app.wait(for: .runningBackground, timeout: 10)
        app.terminate()
        app.launchArguments = dark
        app.launch()
        XCTAssertTrue(line.waitForExistence(timeout: 20))
        XCTAssertEqual(field.value as? String, words + " And the gate.")
        capture("editing dark")
        try tap("conversation.send")
        XCTAssertTrue(mark.waitForExistence(timeout: 5), "The replacement is marked as edited.")
        let corrections = app.staticTexts.matching(NSPredicate(format: "label == %@", words + " And the gate."))
        let correction = corrections.firstMatch
        let firstReply = app.staticTexts["The fence is red."].firstMatch
        XCTAssertTrue(correction.waitForExistence(timeout: 5), "Only the corrected words show.")
        XCTAssertFalse(original.exists)
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(marks.count, 1)
        XCTAssertLessThan(correction.frame.minY, firstReply.frame.minY)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "This replaces my")).firstMatch.exists)
        XCTAssertFalse(line.exists)
        XCTAssertEqual(field.value as? String, "Half a thought")
        XCTAssertTrue(app.staticTexts["The fence and the gate are blue."].firstMatch.waitForExistence(timeout: 15))
        capture("edited dark")

        app.terminate()
        app.launchArguments = light
        app.launch()
        XCTAssertTrue(mark.waitForExistence(timeout: 20), "The mark comes from OpenCode.")
        XCTAssertTrue(correction.exists)
        XCTAssertFalse(original.exists)
        XCTAssertEqual(corrections.count, 1)
        XCTAssertEqual(marks.count, 1)
        XCTAssertLessThan(correction.frame.minY, firstReply.frame.minY)
        XCTAssertEqual(field.value as? String, "Half a thought")
        capture("edited light")
    }
    private func checkSidebarOrder() {
        // The sidebar beside the chat has a view of its own. Its rows still go where they are dropped.
        let first = app.buttons["Neighbor"].firstMatch, second = app.buttons["Garden"].firstMatch
        XCTAssertTrue(second.waitForExistence(timeout: 15))
        XCTAssertLessThan(first.frame.minY, second.frame.minY)
        // Held too briefly the list scrolls, and too long the row's menu opens. A busy simulator misses the moment at times.
        for hold in [0.55, 0.65, 0.5, 0.6, 0.82] where second.frame.minY > first.frame.minY {
            second.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: hold, thenDragTo: first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)),
                       withVelocity: .slow, thenHoldForDuration: 0.5)
            let moved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in second.frame.minY < first.frame.minY }, object: nil)
            print("MENU drag", hold, XCTWaiter.wait(for: [moved], timeout: 4) == .completed)
            capture("sidebar \(hold)")
            if app.buttons["Name and icon"].firstMatch.exists {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                XCTAssertTrue(app.buttons["Name and icon"].firstMatch.waitForNonExistence(timeout: 5))
            }
        }
        XCTAssertLessThan(second.frame.minY, first.frame.minY, "The channels change places.")
        capture("sidebar")
    }

    private func assertMenu(_ name: String, of message: XCUIElement, has labels: [String]) throws {
        try openMenu(of: message, named: name)
        capture("menu items " + name)
        XCTAssertEqual(menuItems().map { $0.components(separatedBy: " ").dropLast().joined(separator: " ") }, labels, name)
        closeMenu(name)
    }

    /// Reads every item in the open menu, again and again.
    private func assertMenuStays(_ name: String, of message: XCUIElement, reacts: Bool = true, for seconds: Double = 4,
                                 while change: () async throws -> Void = {}) async throws {
        try openMenu(of: message, named: name)
        // It opens with a bounce.
        try await Task.sleep(for: .seconds(1))
        let first = menuItems(), start = Date.now
        XCTAssertEqual(first.contains { $0.hasPrefix("👍") }, reacts, "\(name): \(first)")
        try await change()
        var looks = 0
        while Date.now < start.addingTimeInterval(seconds) {
            let items = menuItems()
            looks += 1
            if items != first {
                XCTFail("\(name): the open menu changed at look \(looks).\nWas \(first)\nIs  \(items)")
                break
            }
        }
        print("MENU", name, "looks", looks, first)
        capture("menu " + name)
        closeMenu(name)
    }

    /// A tap beside the menu closes it.
    private func closeMenu(_ name: String) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["message.copy"].firstMatch.waitForNonExistence(timeout: 8), name)
    }

    private func menuItems() -> [String] {
        // The system puts a changed menu over the open one, so there can be several.
        let menus = app.collectionViews.containing(.button, identifier: "message.copy").allElementsBoundByIndex
        func buttons(_ item: any XCUIElementSnapshot) -> [String] {
            let frame = item.frame
            let own = item.elementType == .button ? ["\(item.label) \(Int(frame.minX.rounded())),\(Int(frame.minY.rounded()))"] : []
            return own + item.children.flatMap(buttons)
        }
        // One that is replaced meanwhile can't be read.
        return menus.flatMap { menu in (try? menu.snapshot()).map(buttons) ?? ["replaced"] }
    }

    /// The part of a message that neither the header nor the message box covers. A message of one or two lines
    /// has to be in the open whole, and a longer one far enough for a fingertip.
    private static func open(_ message: CGRect, header: [CGRect], box: [CGRect]) -> CGRect? {
        guard let top = header.map(\.maxY).max(), let bottom = box.map(\.minY).min(), top < bottom else { return nil }
        let open = message.intersection(CGRect(x: message.minX, y: top, width: message.width, height: bottom - top))
        return !open.isNull && open.height >= min(message.height, 44) - 0.5 ? open : nil
    }

    private func openMenu(of message: XCUIElement, named name: String) throws {
        // Where they are depends on the device, its orientation and the keyboard.
        let headerParts: Set = ["conversation.project", "conversation.connections", "conversation.settings", "chat.pin"]
        let boxParts: Set = ["conversation.composer", "conversation.add", "conversation.send", "conversation.edit", "conversation.quote"]
        var header: [CGRect] = [], box: [CGRect] = [], last = CGRect.null, place: CGRect?
        func look(_ item: any XCUIElementSnapshot) {
            if headerParts.contains(item.identifier), !item.frame.isEmpty { header.append(item.frame) }
            if boxParts.contains(item.identifier), !item.frame.isEmpty { box.append(item.frame) }
            item.children.forEach(look)
        }
        // The conversation slides to a new reply.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let before = last
            last = message.exists ? message.frame : .null
            guard !last.isNull, last == before, let screen = try? self.app.snapshot() else { return false }
            (header, box) = ([], [])
            look(screen)
            place = Self.open(last, header: header, box: box)
            return place != nil
        }, object: nil)
        guard XCTWaiter.wait(for: [ready], timeout: 20) == .completed, let place else {
            capture("no message " + name)
            XCTFail("\(name): the message is not in the open. It is at \(last), the header at \(header) and the message box at \(box).")
            throw Failure.missing
        }
        layoutWindow.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: place.minX + 60, dy: place.midY)).press(forDuration: 0.9)
        guard app.buttons["message.copy"].firstMatch.waitForExistence(timeout: 8) else {
            capture("no menu " + name)
            XCTFail("\(name): the message's menu did not open.")
            throw Failure.missing
        }
    }

    // Future Apple setup wiring: launchAndPair only accepts a disposable loopback fixture.
    // The Linux stock runner verifies the wire independently and does not supply these pairing keys.
    func testClaudeSecondAccountOpensHostSignInAndCanCancel() throws {
        let key = "OC_TEST_CLAUDE_HOST_SETUP_PAIR"
        try XCTSkipUnless(ProcessInfo.processInfo.environment[key] != nil, "Use the isolated Claude setup fixture.")
        continueAfterFailure = false
        try openClaudeAgentForFixture(key)

        try tap("opencode.claude.add-account")
        let terminal = app.descendants(matching: .any)["opencode.claude.account-setup.terminal"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 12))
        let connected = terminal.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "opencode.terminal.status", "Shell connected")
        ).firstMatch
        XCTAssertTrue(connected.waitForExistence(timeout: 8))
        let cancel = app.buttons["opencode.claude.account-setup.cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 8) && cancel.isHittable)
        cancel.tap()
        XCTAssertTrue(terminal.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["opencode.claude.add-account"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Fixture first connection"].firstMatch.exists)
    }

    func testClaudeAccountMetersShowSeparateAccessibleValues() async throws {
        let key = "OC_TEST_CLAUDE_ACCOUNT_METERS_PAIR"
        try XCTSkipUnless(ProcessInfo.processInfo.environment[key] != nil, "Use the isolated Claude meter fixture.")
        continueAfterFailure = false
        let options = ProcessInfo.processInfo.environment
        let orientation = options["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        let reading = options["OC_TEST_CLAUDE_VIEW_STATE"] ?? "both"
        try openConnectionsForClaudeFixture(key)
        if reading == "loading" || reading == "failed" { try await claudeFixtureControl("arm", using: key) }
        try openClaudeProvider()
        let largeText = options["OC_TEST_CLAUDE_LARGE_TEXT"] == "1"
        if largeText { try await claudeFixtureControl("large-text", using: key) }

        let first = app.descendants(matching: .any)["opencode.claude.usage.claude-1.5h"].firstMatch
        let second = app.descendants(matching: .any)["opencode.claude.usage.claude-2.5h"].firstMatch
        let signIn = app.buttons["opencode.claude.connection.sign-in"].firstMatch
        let replace = app.buttons["opencode.claude.connection.sign-in-again"].firstMatch
        let scoped = app.staticTexts["This host uses specific Claude profiles. Sign in to the intended account on the host."].firstMatch
        if reading == "reauth-scoped" {
            XCTAssertTrue(scoped.waitForExistence(timeout: 8))
            XCTAssertTrue(app.staticTexts["Sign-in needed"].firstMatch.exists)
            XCTAssertFalse(signIn.exists)
            XCTAssertFalse(replace.exists)
            return
        }
        if reading == "loading" {
            XCTAssertTrue(app.descendants(matching: .any)["opencode.claude.usage.loading"].firstMatch.waitForExistence(timeout: 4))
            XCTAssertFalse(app.staticTexts["2 accounts"].firstMatch.exists)
            capture("claude-agent-loading")
            try await claudeFixtureControl("release", using: key)
        }
        if reading == "unconnected" || reading == "reauth" {
            XCTAssertTrue(signIn.waitForExistence(timeout: 8))
            XCTAssertEqual(signIn.label, reading == "reauth" ? "Replace Claude Code sign-in" : "Use Claude Code sign-in")
            XCTAssertTrue(app.staticTexts[reading == "reauth" ? "Sign-in needed" : "Not connected"].firstMatch.exists)
            XCTAssertFalse(first.exists)
            capture("claude-agent-" + reading)
            return
        }
        if reading == "failed" {
            let retry = app.buttons["opencode.claude.usage.retry"].firstMatch
            XCTAssertTrue(retry.waitForExistence(timeout: 8))
            capture("claude-agent-failed")
            retry.tap()
        }
        XCTAssertTrue(app.descendants(matching: .any)["opencode.claude.account.claude-1"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        let name = options["OC_TEST_CLAUDE_FIRST_NAME"] ?? "Account 1"
        let label = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", name), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [label], timeout: 8), .completed)
        XCTAssertTrue((first.value as? String)?.contains("10% used") == true)
        XCTAssertTrue(app.staticTexts[reading == "single" ? "1 account" : "2 accounts"].firstMatch.exists)
        XCTAssertTrue(app.buttons["opencode.claude.connection.menu"].firstMatch.exists)
        XCTAssertFalse(signIn.exists)
        if reading == "single" {
            XCTAssertTrue(replace.waitForExistence(timeout: 8))
            XCTAssertEqual(replace.label, "Replace Claude Code sign-in")
        } else {
            XCTAssertTrue(scoped.waitForExistence(timeout: 8))
            XCTAssertFalse(replace.exists)
        }
        if reading == "unavailable" {
            XCTAssertTrue(app.staticTexts["Usage unavailable"].firstMatch.exists)
            XCTAssertFalse(second.exists)
        } else if reading != "single" {
            XCTAssertTrue(second.waitForExistence(timeout: 8))
            XCTAssertTrue(second.label.contains("Account 2"))
            XCTAssertTrue((second.value as? String)?.contains("34% used") == true)
        }
        if options["OC_TEST_CLAUDE_FIRST_NAME"] != nil && reading != "single" && reading != "unavailable" {
            XCTAssertTrue(app.staticTexts["Weekly limit reached"].firstMatch.exists)
            let weekly = app.descendants(matching: .any)["opencode.claude.usage.claude-2.week"].firstMatch
            XCTAssertTrue((weekly.value as? String)?.contains("100% used, Resets ") == true)
        }
        if options["OC_TEST_CLAUDE_PROJECT"] != nil, reading == "both" {
            let projects = app.descendants(matching: .any)["opencode.claude.projects.claude-2"].firstMatch
            XCTAssertTrue(projects.waitForExistence(timeout: 8))
            XCTAssertTrue(projects.label.contains("Field Notes"))
        }
        if largeText {
            let title = app.staticTexts[name].firstMatch
            let rename = app.buttons["opencode.claude.rename.claude-1"].firstMatch
            let stacked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                title.exists && rename.exists && rename.frame.minY >= title.frame.maxY
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [stacked], timeout: 8), .completed)
        }
        capture("claude-agent-accounts")
        if options["OC_TEST_CLAUDE_VERIFY_RENAME"] == "1" {
            try tap("opencode.claude.rename.claude-1")
            let field = app.textFields["opencode.claude.rename.name"].firstMatch
            try waitForControl(field, named: "Claude account name")
            XCTAssertEqual(field.value as? String, name)
            if !field.hasFocus { field.tap() }
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: name.count) + "Account 2")
            XCTAssertEqual(field.value as? String, "Account 2")
            let save = app.buttons["opencode.claude.rename.save"].firstMatch
            try waitForControl(save, named: "Save Claude account name")
            XCTAssertTrue(save.isEnabled)
            save.tap()
            let refusal = app.descendants(matching: .any)["opencode.claude.rename.error"].firstMatch
            XCTAssertTrue(refusal.waitForExistence(timeout: 5))
            XCTAssertTrue(refusal.label.contains("The other Claude account already uses that name."))
            XCTAssertEqual(field.value as? String, "Account 2", "Keep the draft in the editor after refusal.")
            field.tap()
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "Account 2".count) + "Harbor")
            XCTAssertEqual(field.value as? String, "Harbor")
            try waitForControl(save, named: "Save corrected Claude account name")
            save.tap()
            XCTAssertTrue(field.waitForNonExistence(timeout: 5))
            let renamed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label BEGINSWITH %@", "Harbor"), object: first)
            XCTAssertEqual(XCTWaiter.wait(for: [renamed], timeout: 8), .completed)
            XCTAssertTrue((first.value as? String)?.contains("10% used") == true)
            XCTAssertTrue(second.label.contains("Account 2"))
            try tap("opencode.claude.connection.menu")
            let remove = app.buttons["Remove connection"].firstMatch
            XCTAssertTrue(remove.waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["Add account"].firstMatch.exists)
            XCTAssertFalse(app.buttons["Use this connection"].firstMatch.exists)
            app.staticTexts["Claude Agent"].firstMatch.tap()
            let help = app.buttons["How to choose by project"].firstMatch
            try waitForControl(help, named: "Claude project guide")
            XCTAssertEqual(help.value as? String, "Collapsed")
            help.tap()
            XCTAssertEqual(help.value as? String, "Expanded")
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "tap Coordinator")).firstMatch.exists)
            capture("claude-agent-project-guide")
            let about = app.buttons["About this provider"].firstMatch
            try waitForControl(about, named: "About Claude Agent")
            about.tap()
            XCTAssertEqual(about.value as? String, "Expanded")
        }
    }

    func testOpenRouterEstimateIsSeparateFromAPIPrices() throws {
        let key = "OC_TEST_OPENROUTER_USAGE_PAIR"
        try XCTSkipUnless(ProcessInfo.processInfo.environment[key] != nil, "Use the isolated OpenRouter usage fixture.")
        continueAfterFailure = false
        let rawNames = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_OPENROUTER_USAGE_NAMES"])
        let names = try JSONDecoder().decode([String].self, from: Data(rawNames.utf8))
        guard names.count == 3 else { XCTFail("Expected two estimated models and one unpriced model."); throw Failure.missing }
        try launchAndPair(key, arguments: ["-unbound.appearance", "1"], verifyDisplayedAddress: true)

        func checkUsage(_ appearance: String) throws {
            try tap("conversation.project", timeout: 20)
            try tap("Usage")
            let total = app.descendants(matching: .any)["usage.total.swap"].firstMatch
            try waitForControl(total, named: "usage.total.swap")
            if !total.label.contains("at API prices") { total.tap() }
            XCTAssertTrue(total.label.contains("$2.00 at API prices"), total.label)
            let estimate = app.descendants(matching: .any)["usage.openrouter.total"].firstMatch
            try waitForVisibleFrame(estimate, named: "OpenRouter estimate total")
            XCTAssertTrue(estimate.label.contains("OpenRouter estimate") && estimate.label.contains("$2.25"), estimate.label)
            capture("usage-openrouter-\(appearance)-totals")

            var rows: [XCUIElement] = []
            for (label, rate, value) in [(names[0], "OpenRouter estimate", "$1.50"), (names[1], "OpenRouter estimate", "$0.75"),
                                         (names[2], "No API price", "No API price")] {
                let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                           label, rate)).firstMatch
                try waitForControl(row, named: label)
                XCTAssertTrue(row.label.contains(value), row.label)
                rows.append(row)
            }
            for row in rows { try waitForVisibleFrame(row, named: "local model price") }
            capture("usage-openrouter-\(appearance)-models")
        }

        try checkUsage("light")
        app.terminate()
        app.launchArguments = ["-unbound.appearance", "2"]
        app.launch()
        try checkUsage("dark")
    }

    func testSavedContextWindowAppearsWhileCatalogIsHeld() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let pairKey = "OC_TEST_CONTEXT_WINDOW_PAIR"
        try XCTSkipUnless(environment[pairKey] != nil, "Use the isolated held catalog fixture.")
        let link = try XCTUnwrap(environment[pairKey])
        let origin = try XCTUnwrap(URLComponents(string: link))
        let controller = try XCTUnwrap(URLComponents(string: try XCTUnwrap(environment["OC_TEST_CONTEXT_WINDOW_CONTROL"])))
        guard origin.scheme == "http", origin.host == "127.0.0.1", origin.port != nil,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.hasPrefix("/auth/connect/"),
              controller.scheme == origin.scheme, controller.host == origin.host, controller.port == origin.port,
              controller.user == nil, controller.password == nil, controller.query == nil, controller.fragment == nil,
              controller.path.hasPrefix("/context-fixture/"), controller.path.hasSuffix("/") else {
            XCTFail("Expected isolated loopback URLs for the stock replay.")
            throw Failure.missing
        }

        func catalog(_ route: String) async throws {
            var address = controller
            address.path += route
            var request = URLRequest(url: try XCTUnwrap(address.url))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            let (body, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204,
                           "Catalog \(route): \(String(decoding: body, as: UTF8.self))")
        }

        try launchAndPair(pairKey, pasteLink: true)
        try tapVisibleButton("conversation.settings", timeout: 18)
        try revealSettingsButton("settings.models").coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        try tap("models.settings.context", timeout: 18)

        let models = [("terra", "200K"), ("sol", "432K"), ("astra", "432K")]
        for (id, wanted) in models {
            let row = app.buttons["models.context.fixture-context/" + id].firstMatch
            try waitForControl(row, named: id + "-context")
            try assertContextAmount("500K", on: row, model: id)
            row.tap()

            if id == "terra" {
                let preset = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "200K")).firstMatch
                try waitForControl(preset, named: "explicit-200K-preset")
                preset.tap()
                XCTAssertTrue(preset.isSelected, "Terra must use the explicit 200K preset.")
            } else {
                let field = app.textFields["context.amount"].firstMatch
                let custom = app.buttons["Other amount"].firstMatch
                try waitForControl(custom, named: id + "-other-amount")
                if !custom.isSelected { custom.tap() }
                XCTAssertTrue(custom.isSelected)
                try waitForControl(field, named: id + "-custom-amount")
                XCTAssertEqual(field.label, "Tokens")
                let value = field.value as? String ?? ""
                let previous = value == field.placeholderValue ? "" : value
                XCTAssertTrue(previous.isEmpty || previous == "500000", "Expected the original 500K or an empty field.")
                if !field.hasFocus { field.tap() }
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count) + "432000")
                XCTAssertEqual(field.value as? String, "432000")
            }

            let save = app.buttons["context.save"].firstMatch
            try waitForControl(save, named: id + "-save")
            XCTAssertTrue(save.isEnabled)
            if id == "terra" { try await catalog("hold") }
            save.tap()
            // The controller checks that a native catalog request is waiting AND
            // the exact limit is already on disk before we inspect the list.
            try await catalog("check/" + id)
            XCTAssertTrue(save.waitForNonExistence(timeout: 5), "Save must return to the list before the catalog replies.")
            try assertContextAmount(wanted, on: row, model: id)
            try waitForVisibleFrame(row, named: id + "-saved-context")
            XCTAssertTrue(row.isHittable, "The saved model row must be visible and selectable.")
            capture(id + "-context-window-before-catalog-release")
            if id != "terra" {
                row.tap()
                let current = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "As it is set up now")).firstMatch
                let field = app.textFields["context.amount"].firstMatch
                let restored = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    (current.exists && current.isSelected && current.label.contains("432K tokens"))
                        || (field.exists && field.value as? String == "432000")
                }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed,
                               "\(id) must reopen at the saved amount while the catalog is still held.")
                capture(id + "-reopened-before-catalog-release")
                try goBack()
                try waitForControl(row, named: id + "-context-after-reopening")
            }
        }
        for (id, wanted) in models {
            try assertContextAmount(wanted, on: app.buttons["models.context.fixture-context/" + id].firstMatch, model: id)
        }
        try await catalog("release")
    }

    private func assertContextAmount(_ amount: String, on row: XCUIElement, model: String) throws {
        let displayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard row.exists else { return false }
            let spoken = row.label + " " + (row.value as? String ?? "")
            return spoken.split { !$0.isLetter && !$0.isNumber }.contains(Substring(amount))
        }, object: row)
        guard XCTWaiter.wait(for: [displayed], timeout: 5) == .completed else {
            capture(model + "-missing-" + amount)
            XCTFail("\(model) should display \(amount), but its row was \(row.exists ? row.label : "missing").")
            throw Failure.missing
        }
    }

    func testPlansShowNamedClaudeAccountMeters() throws {
        let key = "OC_TEST_CLAUDE_PLANS_PAIR"
        try XCTSkipUnless(ProcessInfo.processInfo.environment[key] != nil, "Use the isolated Plans and limits fixture.")
        continueAfterFailure = false
        let wide = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        let reading = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_CLAUDE_PLANS_READING"])
        if let wide { XCUIDevice.shared.orientation = wide == "2" ? .landscapeRight : .landscapeLeft }
        defer { if wide != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair(key)
        try tapVisibleButton("conversation.settings", timeout: 18)
        let plans = try revealSettingsButton("settings.usage")
        let summary = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", "Studio, 0% left"),
                                                 object: plans)
        XCTAssertEqual(XCTWaiter.wait(for: [summary], timeout: 8), .completed)
        plans.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()

        let card = app.descendants(matching: .any)["usage.plan.claude-agent"].firstMatch
        try waitForVisibleFrame(card, named: "Claude plan", timeout: 10)
        var windows = [("claude-1", "Studio", "100% used")]
        if reading == "both" { windows.append(("claude-2", "Account 2", "34% used")) }
        for (id, title, amount) in windows {
            let meter = card.descendants(matching: .any)["usage.plan.claude-agent.\(id).5h"].firstMatch
            XCTAssertTrue(meter.waitForExistence(timeout: 8))
            let named = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "\(title), 5-hour limit"),
                                                    object: meter)
            XCTAssertEqual(XCTWaiter.wait(for: [named], timeout: 8), .completed)
            XCTAssertTrue((meter.value as? String)?.contains(amount) == true)
            XCTAssertTrue((meter.value as? String)?.contains("Resets ") == true)
        }
        let aggregate = card.otherElements.matching(NSPredicate(format: "label == %@ AND value CONTAINS %@",
                                                                 "5-hour limit", "used")).firstMatch
        XCTAssertFalse(aggregate.exists)
        if reading != "both" {
            XCTAssertFalse(card.descendants(matching: .any)["usage.plan.claude-agent.claude-2.5h"].firstMatch.exists)
            XCTAssertEqual(card.staticTexts["Account 2"].firstMatch.exists, reading == "unavailable")
            XCTAssertEqual(card.staticTexts["Usage unavailable"].firstMatch.exists, reading == "unavailable")
        }
        capture("plans-and-limits-claude-accounts")
    }

    func testFlatPlansShowCountedUsageInLightAndDark() throws {
        let key = "OC_TEST_CLAUDE_PLANS_PAIR"
        try XCTSkipUnless(ProcessInfo.processInfo.environment[key] != nil, "Use the isolated Plans and limits fixture.")
        let reading = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_CLAUDE_PLANS_READING"])
        try XCTSkipUnless(reading == "flat", "Only for the flat plans fixture.")
        continueAfterFailure = false
        let unfolded = ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1"
        try launchAndPair(key, arguments: ["-unbound.appearance", "1"], verifyDisplayedAddress: true)

        func check(_ appearance: String) throws {
            try tapVisibleButton("conversation.settings", timeout: 18)
            let row = try revealSettingsButton("settings.usage")
            let summary = row.value as? String ?? ""
            XCTAssertFalse(summary.contains("No subscriptions"),
                           "The settings row must not say there are no subscriptions: \(summary)")
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()

            func text(_ element: XCUIElement, _ needle: String) -> Bool {
                element.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", needle)).firstMatch.exists
            }
            func hasValue(_ element: XCUIElement, _ label: String, _ value: String) -> Bool {
                element.staticTexts.matching(NSPredicate(format: "label == %@ OR (label CONTAINS %@ AND label CONTAINS %@)",
                                                         value, label, value)).firstMatch.exists
            }
            func reveal(_ element: XCUIElement, named name: String) throws {
                for _ in 0..<6 {
                    if element.exists && layoutWindow.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY)) {
                        return
                    }
                    app.swipeUp()
                }
                try waitForVisibleFrame(element, named: name, timeout: 12)
            }

            let claude = app.descendants(matching: .any)["usage.plan.claude-agent"].firstMatch
            try waitForVisibleFrame(claude, named: "Claude", timeout: 12)
            let group = app.descendants(matching: .any)["usage.group.example"].firstMatch
            XCTAssertTrue(group.waitForExistence(timeout: 8), "The provider entry joining the plans is missing.")
            capture("plans-and-limits-claude-entry-\(appearance)")

            let busy = app.descendants(matching: .any)["usage.plan.example-plan"].firstMatch
            let unused = app.descendants(matching: .any)["usage.plan.example-plan-2"].firstMatch
            let credits = app.descendants(matching: .any)["usage.balances"].firstMatch
            try reveal(busy, named: "Example 1")
            XCTAssertTrue(credits.waitForExistence(timeout: 8), "API credits group is missing.")
            XCTAssertLessThan(claude.frame.maxY, group.frame.minY, "The Claude entry comes before the provider entry.")
            XCTAssertLessThan(busy.frame.maxY, unused.frame.minY, "Plans keep their order inside the entry.")
            XCTAssertLessThan(group.frame.maxY, credits.frame.minY, "The provider entry sits above API credits.")
            XCTAssertTrue(group.staticTexts["Example"].firstMatch.exists, "The entry names the provider once.")
            XCTAssertEqual(busy.staticTexts.matching(NSPredicate(format: "label == %@", "Plan")).count, 0,
                           "The generic Plan line is left out.")

            for needle in ["Example 1", "No usage limit", "$0.99", "Answering now", "3 of 16",
                           "Waiting", "Peak today", "Counting since", "Today", "Last 7 days", "42", "231M",
                           "$12.10", "1,204", "9.2B", "$176.30", "2.1 s",
                           "Average over the last 15 minutes.", "Counted on this server"] {
                XCTAssertTrue(text(busy, needle), "Busy plan is missing \(needle).")
            }
            XCTAssertTrue(hasValue(busy, "Waiting", "2"), "Busy plan is missing the waiting count.")
            XCTAssertTrue(hasValue(busy, "Peak today", "12"), "Busy plan is missing today’s peak.")
            let notes = group.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Counted on this server")).count
            XCTAssertEqual(notes, 1, "The server-counted note appears once for the provider entry.")
            XCTAssertTrue(text(group, "Example (pay as you go)"), "Pay-as-you-go credit belongs under the provider entry.")
            XCTAssertTrue(text(group, "$0.99 left"), "The provider entry keeps the pay-as-you-go balance.")
            XCTAssertTrue(text(credits, "Other Credit") && text(credits, "$8.42 left"), "Other credits stay under API credits.")
            XCTAssertFalse(text(credits, "Example (pay as you go)"), "The same provider's credit is not repeated under API credits.")
            capture("plans-and-limits-flat-plans-\(appearance)")

            if unfolded {
                let window = layoutWindow.frame
                XCTAssertTrue(window.contains(CGPoint(x: busy.frame.midX, y: busy.frame.midY))
                              && window.contains(CGPoint(x: unused.frame.midX, y: unused.frame.midY)),
                              "Both plans fit in view together on the unfolded width.")
            } else {
                try reveal(unused, named: "Example 2")
            }
            try waitForVisibleFrame(unused, named: "Example 2", timeout: 12)
            for needle in ["Example 2", "No usage limit", "$1.00", "Answering now", "0 of 16",
                           "Waiting", "Peak today", "Tokens", "0", "$0.00"] {
                XCTAssertTrue(text(unused, needle), "Unused plan is missing \(needle).")
            }
            XCTAssertFalse(text(unused, "Counting since"), "An unknown peak start is left out.")
            XCTAssertFalse(text(unused, "Wait before an answer starts"), "A plan without recent answers has no wait to show.")
            capture("plans-and-limits-flat-plans-\(appearance)-second")

            let placement = app.switches["usage.placeOpenScaleWorkers"].firstMatch
            try revealSettingsControl(placement, named: "usage.placeOpenScaleWorkers")
            XCTAssertEqual(placement.value as? String, "1", "Worker placement must start from the server’s setting.")
            XCTAssertTrue(placement.label.contains("Use the other plan when one is full"),
                          "Worker placement switch is missing its wording: \(placement.label)")
            XCTAssertTrue(group.frame.contains(CGPoint(x: placement.frame.midX, y: placement.frame.midY)),
                          "The placement switch belongs inside the provider entry.")
            XCTAssertGreaterThan(placement.frame.minY, unused.frame.maxY, "The placement switch sits below the plans.")
            capture("plans-and-limits-worker-placement-\(appearance)")
            if appearance == "light" {
                placement.tap()
                let message = app.staticTexts["This setting couldn't be saved. Try again."].firstMatch
                XCTAssertTrue(message.waitForExistence(timeout: 6), "A failed placement save must say so.")
                XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "This setting couldn't be saved. Try again.")).count, 1,
                               "The failed save says so once, at the switch.")
                let backOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: placement)
                XCTAssertEqual(XCTWaiter.wait(for: [backOn], timeout: 5), .completed, "A failed save must put the switch back.")
                capture("plans-and-limits-worker-placement-error-\(appearance)")
                try revealSettingsControl(placement, named: "usage.placeOpenScaleWorkers")
                // The failed save moved the server revision; reloading it makes the very next tap work.
                try setSettingsSwitch(placement, named: "worker-placement", to: false)
                XCTAssertTrue(message.waitForNonExistence(timeout: 5))
                try revealSettingsControl(placement, named: "usage.placeOpenScaleWorkers")
                try setSettingsSwitch(placement, named: "worker-placement", to: true)
            }
        }

        try check("light")
        app.terminate()
        app.launchArguments = ["-unbound.appearance", "2"]
        app.launch()
        try check("dark")
    }

    private func openClaudeAgentForFixture(_ pairKey: String) throws {
        try openConnectionsForClaudeFixture(pairKey)
        try openClaudeProvider()
    }

    private func openConnectionsForClaudeFixture(_ pairKey: String) throws {
        try launchAndPair(pairKey)
        if ProcessInfo.processInfo.environment["OC_TEST_CLAUDE_PROJECT"] != nil {
            try selectProactiveChannel("OC_TEST_CLAUDE_PROJECT", titled: "Field Notes")
        }
        try tapVisibleButton("conversation.settings", timeout: 18)
        let connections = try revealSettingsButton("settings.connections")
        connections.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        if ProcessInfo.processInfo.environment["OC_TEST_CLAUDE_VIEW_STATE"] == "unconnected" {
            let directory = app.buttons["Sign in to a model provider"].firstMatch
            try waitForControl(directory, named: "Model provider directory")
            directory.tap()
        }
        try waitForControl(app.descendants(matching: .any)["opencode.provider.claude-agent"].firstMatch, named: "Claude Agent provider")
    }

    private func openClaudeProvider() throws {
        try tap("opencode.provider.claude-agent")
        XCTAssertTrue(app.staticTexts["Claude Agent"].firstMatch.waitForExistence(timeout: 8))
    }

    private func claudeFixtureControl(_ action: String, using pairKey: String) async throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment[pairKey])
        var url = try XCTUnwrap(URLComponents(string: link))
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw Failure.missing }
        url.path = "/claude-fixture/" + action
        var request = URLRequest(url: try XCTUnwrap(url.url))
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
    }

    func testRemoteMCPSignIn() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OC_SIGN_IN_PAIR"] != nil,
                          "Use the isolated browser sign-in fixture.")
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_SIGN_IN_PAIR")
        try tapVisibleButton("conversation.connections", timeout: 18)
        try tap("plugins.search")
        let search = app.textFields["plugins.search"].firstMatch
        search.typeText("gmail\n")
        XCTAssertTrue(app.descendants(matching: .any)["plugins.preset.composio"].firstMatch.waitForExistence(timeout: 10))
        capture("31-gmail")
        try tap("plugins.preset.composio")
        XCTAssertTrue(app.descendants(matching: .any)["opencode-mcp.guide.composio"].firstMatch.waitForExistence(timeout: 8))
        capture("62-composio-guide")
        try goBack()
        app.buttons["Clear search"].firstMatch.tap()
        search.tap()
        search.typeText("recap\n")
        let signIn = app.buttons["opencode-mcp.sign-in.recap-fixture"].firstMatch
        try waitForControl(signIn, named: "test-service-sign-in")
        capture("32-recap")
        signIn.tap()
        let connected = app.buttons["opencode-mcp.disconnect.recap-fixture"].firstMatch
        if !connected.waitForExistence(timeout: 35) {
            capture("missing-browser-return")
            XCTFail("Sign-in did not return to the connected service.")
        }
        XCTAssertFalse(app.secureTextFields["opencode.provider.authorization"].firstMatch.exists)
        capture("33-signed-in")
    }

    // The test runner acts as a second paired client of this disposable loopback
    // server. Leave the app untouched while its live connection count changes.
    private func verifyLiveConnectionChanges(_ counter: XCUIElement) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let raw = environment["OC_PLUGIN_TEST_PEER"],
              let url = URL(string: raw), url.scheme == "http", url.host == "127.0.0.1",
              let port = url.port, url.path.hasPrefix("/auth/connect/"),
              let original = environment["OC_PLUGIN_TEST_PAIR"].flatMap(URL.init(string:)),
              original.host == url.host, original.port == port, original != url else { throw Failure.missing }
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        let (data, response) = try await client.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = payload["token"] as? String, !token.isEmpty else { throw Failure.missing }
        for (action, count) in [("disconnect", 1), ("connect", 2)] {
            let path = "http://127.0.0.1:\(port)/api/experimental/mcp/mock-docs/\(action)"
            var request = URLRequest(url: try XCTUnwrap(URL(string: path)))
            request.httpMethod = "POST"
            request.setValue("Basic " + Data("opencode:\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
            let (_, result) = try await client.data(for: request)
            guard let http = result as? HTTPURLResponse, (200...299).contains(http.statusCode) else { throw Failure.missing }
            let updated = counter.wait(for: \.label, toEqual: "\(count) connected", timeout: 12)
            if !updated { capture("missing-connection-change-" + action) }
            XCTAssertTrue(updated, "The open Connections screen should reflect a peer's \(action).")
        }
        capture("10-connections-reconnected")
    }

    func testNativePluginInstallAndRemove() async throws {
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_PLUGIN_TEST_PAIR")
        try tapVisibleButton("conversation.connections", timeout: 18)
        let counter = app.buttons["plugins.connected.count"].firstMatch
        XCTAssertTrue(counter.waitForExistence(timeout: 12))
        if let expected = ProcessInfo.processInfo.environment["OC_PLUGIN_TEST_CONNECTIONS"] {
            XCTAssertTrue(counter.wait(for: \.label, toEqual: expected + " connected", timeout: 12))
        }
        capture("10-connections-directory")
        try await verifyLiveConnectionChanges(counter)
        try installAndRemovePlugin()
    }

    private func installAndRemovePlugin() throws {
        let models = app.buttons["Models"].firstMatch
        try waitForControl(models, named: "Models", timeout: 6) {
            self.app.scrollViews["plugins.categories"].firstMatch.swipeLeft()
        }
        models.tap()
        let showMoreID = "opencode.providers.show-more"
        let moreProviders = try revealSettingsButton(showMoreID, aboveSearch: true)
        capture("11-providers-preview")
        let provider = try revealSettingsButton("opencode.provider.openai", aboveSearch: true)
        provider.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        let modelsHeading = app.staticTexts["Chat models"].firstMatch
        try waitForVisibleFrame(app.staticTexts["OpenAI"].firstMatch, named: "openai-provider-title")
        XCTAssertTrue(modelsHeading.waitForExistence(timeout: 8))
        capture("63-provider-details")
        try goBack()
        XCTAssertTrue(modelsHeading.waitForNonExistence(timeout: 6))
        let expansion = try revealSettingsButton(showMoreID, aboveSearch: true)
        expansion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(moreProviders.waitForNonExistence(timeout: 5))
        try tap("plugins.connected.count")
        try tap("plugins.connected.count")
        try openPluginDetails("ponytail", matching: "Ponytail")
        try installSelectedPlugin()
        try removeSelectedPlugin()
    }

    func testBundledMakePluginInstallAndRemove() throws {
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_MAKE_PLUGIN_PAIR")
        try tapVisibleButton("conversation.settings", timeout: 18)
        try openSettingsConnections()
        try openPluginDetails("unbound.artifacts", matching: "Unbound Artifacts")
        XCTAssertTrue(app.staticTexts["Unbound Artifacts"].firstMatch.waitForExistence(timeout: 5))
        try installSelectedPlugin()

        try goBack()
        XCTAssertTrue(app.descendants(matching: .any)["plugin.status"].firstMatch.waitForNonExistence(timeout: 6))
        try leaveSettingsConnections()
        let server = try revealSettingsButton("settings.server")
        server.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try tap("opencode.reload")
        try tap("opencode.reload.confirm")
        XCTAssertTrue(app.staticTexts["OpenCode reloaded the configuration."].firstMatch.waitForExistence(timeout: 45))
        try leaveSettingsPage()

        try openSettingsConnections()
        try openPluginDetails("unbound.artifacts", matching: "Unbound Artifacts")
        let status = app.descendants(matching: .any)["plugin.status"].firstMatch
        XCTAssertTrue(waitForLabel("Installed", on: status, timeout: 15))
        try removeSelectedPlugin(confirming: "Unbound Artifacts")
    }

    func testBundledProactivePluginInstallAndRemove() throws {
        try verifyBundledPluginInstallAndRemove(
            pairKey: "OC_PROACTIVE_PLUGIN_PAIR", id: "unbound.proactive", title: "Unbound Proactive"
        )
    }

    func testBundledNanolizePluginInstallAndRemove() throws {
        try verifyBundledPluginInstallAndRemove(
            pairKey: "OC_NANOLIZE_PLUGIN_PAIR", id: "unbound.nanolize", title: "Nanolize"
        )
    }

    func testBundledChromePluginInstallAndRemove() throws {
        try verifyBundledPluginInstallAndRemove(
            pairKey: "OC_CHROME_PLUGIN_PAIR", id: "unbound.chrome", title: "Unbound Chrome"
        )
    }

    private func verifyBundledPluginInstallAndRemove(pairKey: String, id: String, title: String) throws {
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair(pairKey)
        try tapVisibleButton("conversation.settings", timeout: 18)
        try openSettingsConnections()
        try openPluginDetails(id, matching: title)
        XCTAssertTrue(app.staticTexts[title].firstMatch.waitForExistence(timeout: 8))
        capture(id + "-details")
        try installSelectedPlugin()
        if id == "unbound.proactive" {
            try goBack()
            XCTAssertTrue(app.descendants(matching: .any)["plugin.status"].firstMatch.waitForNonExistence(timeout: 6))
            try leaveSettingsConnections()
            try verifyCheckInPreferences()
            try tap("Done")
            try selectProactiveChannel("OC_PROACTIVE_PLUGIN_PROJECT", titled: "Release notes")
            let startID = try verifyProactiveTaskReview()
            try selectProactiveChannel("OC_PROACTIVE_PLUGIN_ROOT", titled: "Everything")
            try verifyDailyProactiveProposal()
            try verifyContextualChatFollowUp()
            try selectProactiveChannel("OC_PROACTIVE_PLUGIN_PROJECT", titled: "Release notes")
            try startProactiveTask(startID)
            try tapVisibleButton("conversation.settings", timeout: 18)
            try openSettingsConnections()
            try openPluginDetails(id, matching: title)
        }
        try removeSelectedPlugin(confirming: title)
    }

    private func verifyCheckInPreferences() throws {
        try tap("settings.proactive")
        let brief = app.switches["brief.on"].firstMatch
        try waitForControl(brief, named: "morning-brief")
        capture("65-proactive")
        let follow = app.switches["proactive.followUps"].firstMatch
        let more = app.switches["proactive.more"].firstMatch
        revealFormRow(follow)
        XCTAssertEqual(follow.value as? String, "1")
        revealFormRow(more)
        XCTAssertEqual(more.value as? String, "1")
        capture("65-check-in-preferences")
        try setSettingsSwitch(follow, named: "follow-up-preferences", to: false)
        XCTAssertTrue(more.waitForNonExistence(timeout: 5))
        try setSettingsSwitch(follow, named: "follow-up-preferences", to: true)
        revealFormRow(more)
        XCTAssertEqual(more.value as? String, "1")
        try leaveSettingsPage()
    }

    /// A form creates its rows only as they scroll in, so a short window may not have built this one yet.
    private func revealFormRow(_ row: XCUIElement, below: Bool = true) {
        for _ in 0..<5 where !row.waitForExistence(timeout: 2) {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: below ? 0.74 : 0.5))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: below ? 0.5 : 0.74))
            from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
    }

    private func selectProactiveChannel(_ key: String, titled title: String) throws {
        let id = try XCTUnwrap(ProcessInfo.processInfo.environment[key])
        let sidebar = app.buttons["sidebar.new"].firstMatch
        if !sidebar.exists || !sidebar.isHittable { try tap("conversation.sidebar") }
        let target = key == "OC_PROACTIVE_PLUGIN_ROOT" ? "sidebar.everything" : "session." + id
        // The keyboard can cover the channels in a short window. Scrolling the sidebar puts it away.
        let keyboard = app.keyboards.firstMatch
        let main = app.buttons["sidebar.everything"].firstMatch
        if keyboard.exists, main.exists, main.isHittable {
            main.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.04, thenDragTo: app.buttons["sidebar.new"].firstMatch
                    .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Scrolling the sidebar should put the keyboard away.")
        }
        try tap(target)
        let heading = app.buttons["conversation.project"].firstMatch
        XCTAssertTrue(waitForLabel(title, on: heading, timeout: 12))
        // Let the channel finish opening before the next step uses the dock.
        let opening = app.staticTexts["Opening conversation…"].firstMatch
        if opening.waitForExistence(timeout: 1) {
            XCTAssertTrue(opening.waitForNonExistence(timeout: 30), "The channel must finish opening.")
        }
        Thread.sleep(forTimeInterval: 0.6)
    }

    private func verifyDailyProactiveProposal() throws {
        let heading = app.buttons["conversation.project"].firstMatch
        XCTAssertTrue(waitForLabel("Everything", on: heading, timeout: 12))
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let suggestion = app.buttons["conversation.brief.suggestion.0"].firstMatch
        try waitForControl(suggestion, named: "daily-brief-suggestion", timeout: 25)
        capture("59-brief-before-open")
        let briefHeading = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "Good ", "Hello")).firstMatch
        try waitForVisibleFrame(briefHeading, named: "daily-brief-heading", timeout: 8)
        suggestion.tap()
        let title = app.staticTexts["proposal.title"].firstMatch
        let first = app.descendants(matching: .any)["proposal.step.0"].firstMatch
        let next = app.descendants(matching: .any)["proposal.step.1"].firstMatch
        let start = app.buttons["proposal.start"].firstMatch
        // The suggestion opens where it was, inside the conversation.
        try waitForVisibleFrame(title, named: "daily-proposal-title")
        let close = app.buttons["proposal.close"].firstMatch
        try waitForVisibleFrame(close, named: "daily-proposal-close")
        XCTAssertTrue(close.label.hasPrefix("Collapse "), close.label)
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        XCTAssertTrue(next.exists)
        XCTAssertTrue(start.exists)
        XCTAssertTrue(first.label.contains("Notes.md"))
        XCTAssertTrue(next.label.contains("missing tests"))
        XCTAssertTrue(composer.isHittable, "A suggestion must not cover the conversation.")
        capture("59-daily-proposal")
        let headingY = briefHeading.frame.minY
        close.tap()
        try waitForControl(suggestion, named: "collapsed-daily-brief-suggestion")
        XCTAssertTrue(start.waitForNonExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 0.7)
        capture("59-brief-after-close")
        XCTAssertEqual(briefHeading.frame.minY, headingY, accuracy: 2, "Closing must keep the brief heading in place.")
        suggestion.tap()
        try waitForControl(start, named: "reopened-daily-proposal", timeout: 12)
        try closeProposal()
        XCTAssertTrue(start.waitForNonExistence(timeout: 8))
        try waitForControl(suggestion, named: "menu-closed-daily-brief-suggestion")
        XCTAssertTrue(waitForLabel("Everything", on: heading, timeout: 10))
        try waitForControl(composer, named: "same-conversation-after-review")
        XCTAssertFalse(app.buttons["chat.parent"].firstMatch.exists)
    }

    private func closeProposal() throws {
        try tap("proposal.more")
        try tap("Close")
    }

    private func verifyContextualChatFollowUp() throws {
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        composer.tap()
        composer.typeText("Show me the workshop note.")
        try tap("conversation.send")
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The workshop note is ready to file.")).firstMatch
        let followUp = app.buttons["conversation.follow-up.chat.0"].firstMatch
        try waitForVisibleFrame(reply, named: "contextual-reply", timeout: 25)
        try waitForControl(followUp, named: "contextual-follow-up")
        XCTAssertEqual(followUp.label, "File it in L&D")
        XCTAssertGreaterThanOrEqual(followUp.frame.minY, reply.frame.maxY - 1)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "quick_action")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "L&amp;D")).firstMatch.exists)

        let draft = "Finish the workshop summary later."
        try waitForControl(composer, named: "contextual-follow-up-draft")
        composer.tap()
        // XCTest types far faster than a person. In a narrow Duo column, that burst
        // can lose a space where the line wraps, so type this draft a word at a time.
        for (index, word) in draft.split(separator: " ").enumerated() {
            if index > 0 { composer.typeText(" ") }
            composer.typeText(String(word))
        }
        XCTAssertEqual(composer.value as? String, draft)
        try selectProactiveChannel("OC_PROACTIVE_PLUGIN_PROJECT", titled: "Release notes")
        try selectProactiveChannel("OC_PROACTIVE_PLUGIN_ROOT", titled: "Everything")
        try waitForVisibleFrame(composer, named: "saved-contextual-follow-up-draft")
        XCTAssertEqual(composer.value as? String, draft)
        try waitForControl(followUp, named: "follow-up-with-existing-draft")
        capture("60-contextual-follow-up")
        followUp.tap()
        let report = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Filed the workshop note in L&D.")).firstMatch
        try waitForVisibleFrame(report, named: "native-follow-up-report", timeout: 30)
        let choice = app.buttons["conversation.follow-up.chat.1"].firstMatch
        try waitForControl(choice, named: "defer-follow-up")
        XCTAssertEqual(choice.label, "Not yet")
        XCTAssertEqual(followUp.label, "Finish it")
        XCTAssertGreaterThanOrEqual(choice.frame.minX, followUp.frame.maxX - 1)
        XCTAssertTrue(report.label.contains("workshop draft PR 12"))
        XCTAssertEqual(composer.value as? String, draft)
        XCTAssertFalse(app.buttons["chat.parent"].firstMatch.exists)
        assertConversationOnly()
        capture("61-contextual-follow-up-result")
        choice.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try waitForVisibleFrame(app.staticTexts["I’ll leave the draft as it is."].firstMatch,
                                named: "deferred-follow-up", timeout: 20)
        XCTAssertTrue(followUp.waitForNonExistence(timeout: 8))
        XCTAssertTrue(choice.waitForNonExistence(timeout: 8))
        XCTAssertEqual(composer.value as? String, draft)
    }

    /// Reviews the suggestion in Tasks and the same card in the conversation before starting it.
    private func verifyProactiveTaskReview() throws -> String {
        let split = hasWideSidebar
        // The wide Tasks pane filters with its channel menu; a phone uses the scope menu.
        let channel = app.buttons[split ? "tasks.channel" : "tasks.scope"].firstMatch
        if !split || !channel.waitForExistence(timeout: 8) { try openTasks() }
        // The Tasks scope menu can be on screen yet not report itself hittable to XCTest.
        try waitForVisibleFrame(channel, named: "task-board", timeout: 20)
        XCTAssertFalse(app.buttons["proactive.brief"].firstMatch.exists, "The brief belongs in the chat.")
        let start = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "proactive.start.")).firstMatch
        try waitForVisibleFrame(start, named: "proactive.start", timeout: 25)
        let suggestion = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "proactive.suggestion.")).firstMatch
        try waitForVisibleFrame(suggestion, named: "task-suggestion", timeout: 15)
        let suggestionY = suggestion.frame.minY
        suggestion.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let taskClose = app.buttons["proposal.close"].firstMatch
        try waitForVisibleFrame(taskClose, named: "task-suggestion-card", timeout: 12)
        XCTAssertTrue(taskClose.label.hasPrefix("Collapse "), taskClose.label)
        taskClose.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try waitForVisibleFrame(suggestion, named: "collapsed-task-suggestion", timeout: 12)
        XCTAssertEqual(suggestion.frame.minY, suggestionY, accuracy: 2, "Closing must keep the Tasks suggestion in view.")
        try waitForVisibleFrame(start, named: "proactive.start.afterCollapse", timeout: 12)
        XCTAssertFalse(app.descendants(matching: .any)["tasks.empty"].firstMatch.exists)
        let startID = start.identifier
        XCTAssertTrue(startID.hasPrefix("proactive.start."))
        capture("54-suggested-task")
        // The same suggestion is in the conversation, where it arrived. Review it
        // there before starting it once in Tasks.
        try tapTasksClose()
        let inline = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "proactive.inline.review.")).firstMatch
        try waitForControl(inline, named: "inline-suggestion", timeout: 18)
        let headerY = inline.frame.minY
        capture("57-inline-suggestion")
        inline.tap()
        let close = app.buttons["proposal.close"].firstMatch
        try waitForControl(close, named: "review-suggestion", timeout: 12)
        let openedY = close.frame.minY
        XCTAssertLessThanOrEqual(openedY, headerY + 2, "Opening must not push the tapped row down.")
        capture("58-review-suggestion")
        close.tap()
        try waitForControl(inline, named: "collapsed-inline-suggestion")
        Thread.sleep(forTimeInterval: 0.7)
        capture("58-closed-inline-suggestion")
        XCTAssertEqual(inline.frame.minY, openedY, accuracy: 2, "Closing must keep the same row in view.")
        inline.tap()
        try waitForControl(close, named: "reopened-inline-suggestion")
        let reopenedY = close.frame.minY
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        let escaped = close.waitForNonExistence(timeout: 8)
        if !escaped {
            // The simulator's synthetic Escape is unreliable; close with the card's own button when it doesn't arrive.
            close.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        try waitForControl(inline, named: "escape-collapsed-inline-suggestion")
        Thread.sleep(forTimeInterval: 0.7)
        XCTAssertEqual(inline.frame.minY, reopenedY, accuracy: 2, "Escape must keep the same row in view.")
        return startID
    }

    /// Starts the suggestion after both reviews and the brief have been checked.
    private func startProactiveTask(_ startID: String) throws {
        let split = hasWideSidebar
        let start = app.buttons[startID].firstMatch
        let inline = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "proactive.inline.review.")).firstMatch
        try openTasks()
        if !split { XCTAssertTrue(inline.waitForNonExistence(timeout: 6), "Chat must release its controls when Tasks opens.") }
        try waitForVisibleFrame(start, named: "start-suggested-task", timeout: 15)
        try tapVisibleButton(startID, timeout: 15)
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tasks.row.")).firstMatch
        try waitForVisibleFrame(row, named: "started-proactive-task", timeout: 30)
        XCTAssertTrue(start.waitForNonExistence(timeout: 18))
        XCTAssertTrue(inline.waitForNonExistence(timeout: 18), "A started suggestion must leave the conversation too.")
        capture("56-started-task")
        if !split { try tapTasksClose() }
    }

    private func openPluginDetails(_ id: String, matching name: String) throws {
        let search = app.textFields["plugins.search"].firstMatch
        try waitForControl(search, named: "plugins.search")
        search.tap()
        search.typeText(name + "\n")
        try tap("plugins.opencode-extension." + id)
    }

    private func openSettingsConnections() throws {
        let row = try revealSettingsButton("settings.connections")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        let add = app.buttons["connections.add"].firstMatch
        revealFormRow(add)
        try revealSettingsControl(add, named: "connections-add")
        add.tap()
        try waitForVisibleFrame(app.textFields["plugins.search"].firstMatch, named: "connections-screen")
    }

    /// A wide iPad keeps the settings list beside the page, so there is nothing to go back from.
    private var settingsBesideList: Bool {
        app.textFields["settings.search"].firstMatch.exists && app.staticTexts["Settings"].firstMatch.exists
            && !app.navigationBars["Settings"].firstMatch.exists
    }

    private func leaveSettingsConnections() throws {
        if settingsBesideList { try goBack(); return }
        try tap("native-connections.close")
        try waitForControl(app.buttons["connections.add"].firstMatch, named: "connections-overview")
        try goBack()
    }

    private func leaveSettingsPage() throws {
        if !settingsBesideList { try goBack() }
    }

    private func setSettingsSwitch(_ toggle: XCUIElement, named name: String, to enabled: Bool) throws {
        try waitForControl(toggle, named: name)
        let width = toggle.frame.width
        XCTAssertGreaterThan(width, 0)
        // A Form switch can expose the entire row as its accessibility frame.
        let trailingSwitch = 1 - min(0.5, 27 / width)
        toggle.coordinate(withNormalizedOffset: CGVector(dx: trailingSwitch, dy: 0.5)).tap()
        let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", enabled ? "1" : "0"),
                                               object: toggle)
        if XCTWaiter.wait(for: [state], timeout: 5) != .completed {
            capture("unchanged-" + name)
            XCTFail("The \(name) switch did not turn \(enabled ? "on" : "off").")
            throw Failure.missing
        }
    }

    private func installSelectedPlugin() throws {
        try tap("plugin.install", timeout: 15)

        let installed = app.descendants(matching: .any)["plugin.status"].firstMatch
        if !waitForLabel("Installed", on: installed, timeout: 4) {
            reloadIfPending(installed, label: "Configured")
        }
        let loaded = waitForLabel("Installed", on: installed, timeout: 45)
        if !loaded { capture("plugin-install-missing") }
        XCTAssertTrue(loaded)
        capture("12-plugin-installed")
    }

    private func removeSelectedPlugin(confirming name: String? = nil) throws {
        let status = app.descendants(matching: .any)["plugin.status"].firstMatch
        let remove = app.buttons["plugin.remove"].firstMatch
        // Remove is in a fixed footer; scrolling the directory or detail cannot reveal it.
        try waitForVisibleFrame(remove, named: "plugin.remove", timeout: 12)
        capture("12-plugin-remove-visible")
        try tapVisibleButton("plugin.remove")
        if let name {
            let confirmation = app.alerts.firstMatch
            XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
            let title = "Remove " + name + "?"
            XCTAssertTrue(confirmation.staticTexts[title].exists)
            capture("12-plugin-remove-confirmation")
            try tap("plugin.remove.cancel", timeout: 5)
            XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
            try tap("plugin.remove", timeout: 12)
        }
        try tap("plugin.remove.confirm", timeout: 5)
        let install = app.buttons["plugin.install"].firstMatch
        if !install.waitForExistence(timeout: 4) {
            reloadIfPending(status, label: "Removal pending")
        }
        if !install.waitForExistence(timeout: 42) { capture("plugin-remove-missing") }
        XCTAssertTrue(install.exists)
        XCTAssertTrue(status.waitForNonExistence(timeout: 5))
        capture("13-plugin-removed")
    }

    private func waitForLabel(_ label: String, on element: XCUIElement, timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: "exists == true AND label == %@", label)
        let match = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [match], timeout: timeout) == .completed
    }

    private func reloadIfPending(_ status: XCUIElement, label: String) {
        guard waitForLabel(label, on: status, timeout: 5) else { return }
        let reload = app.buttons["opencode.reload"].firstMatch
        if !reload.exists || !reload.isHittable { app.swipeDown() }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: reload)
        guard XCTWaiter.wait(for: [ready], timeout: 4) == .completed, status.exists, status.label == label else { return }
        capture(label == "Configured" ? "11-plugin-configured" : "12-plugin-removal-pending")
        reload.tap()
        let confirm = app.buttons["opencode.reload.confirm"].firstMatch
        if confirm.waitForExistence(timeout: 4) { confirm.tap() }
    }

    private func goBack() throws {
        // Duo places Back in the system side column, outside the navigation bar.
        let back = app.buttons["BackButton"].firstMatch
        if back.waitForExistence(timeout: 1), back.isHittable { back.tap(); return }
        let visible = app.navigationBars.buttons.allElementsBoundByIndex.first { $0.isHittable }
        try XCTUnwrap(visible).tap()
    }

    /// Some are in the header. Everything else is behind +.
    private func tapComposerControl(_ id: String) throws {
        let direct = app.buttons[id].firstMatch
        if direct.waitForExistence(timeout: 2) { return try tapVisibleButton(id) }
        try tap("conversation.add")
        try tap(id)
    }

    private func openModelPicker() throws { try tapComposerControl("conversation.model.choose") }

    /// From the list or the panel itself. A tap outside closes everything the + button opened.
    private func closeComposer() {
        let photos = app.buttons["conversation.photos"].firstMatch
        let outside = app.descendants(matching: .any)["PopoverDismissRegion"].firstMatch
        if outside.exists { outside.tap() }
        else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08)).tap() }
        XCTAssertTrue(photos.waitForNonExistence(timeout: 10))
    }

    private func assertModel(_ name: String, option: String, effort: String? = nil) throws {
        try openModelPicker()
        let field = app.textFields["models.search"].firstMatch
        try waitForControl(field, named: "models.search")
        field.tap()
        field.typeText(name + "\n")
        let row = app.buttons["models.select." + option].firstMatch
        try waitForControl(row, named: "selected-model")
        XCTAssertTrue(row.isSelected)
        try tap("composer.back")
        XCTAssertTrue(field.waitForNonExistence(timeout: 10))
        if let effort { try assertEffort(effort) }
        closeComposer()
    }

    private func assertEffort(_ name: String) throws {
        let slider = app.sliders["composer.effort"].firstMatch
        try waitForControl(slider, named: "composer-effort")
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value ==[c] %@", name), object: slider)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 12), .completed, "\(slider.value ?? "")")
    }

    private func verifyModelPicker() throws {
        try openModelPicker()
        let field = app.textFields["models.search"].firstMatch
        try waitForControl(field, named:"models.search")
        XCTAssertGreaterThan(field.frame.width, 140)
        let second = app.buttons["models.select.omlx/second"].firstMatch
        XCTAssertTrue(app.staticTexts["Used in this project"].firstMatch.waitForExistence(timeout: 16))
        capture("17-model-picker")
        field.tap()
        field.typeText("second\n")
        try waitForControl(second, named: "models.second", timeout: 18)
        XCTAssertGreaterThan(second.frame.width, 120)
        XCTAssertFalse(app.buttons["models.select.omlx/first"].firstMatch.exists)
        try tap("models.select.omlx/second")
        // Choosing a model goes back to the panel, where its effort and window are.
        XCTAssertTrue(field.waitForNonExistence(timeout:10))
        XCTAssertTrue(app.buttons["conversation.photos"].firstMatch.waitForExistence(timeout: 6))
        let singleEffort = app.buttons["composer.effort"].firstMatch
        try waitForControl(singleEffort, named: "single-effort")
        XCTAssertFalse(app.sliders["composer.effort"].firstMatch.exists)
        singleEffort.tap()
        let medium = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value ==[c] %@", "Medium"), object: singleEffort)
        XCTAssertEqual(XCTWaiter.wait(for: [medium], timeout: 12), .completed)
        closeComposer()
        try assertModel("second", option: "omlx/second")
        try openModelPicker()
        let search = app.textFields["models.search"].firstMatch
        try waitForControl(search, named: "models.search")
        search.tap()
        search.typeText("first\n")
        try tap("models.select.omlx/first")
        XCTAssertTrue(search.waitForNonExistence(timeout:10))
        let slider = app.sliders["composer.effort"].firstMatch
        try waitForControl(slider, named: "composer-effort")
        slider.adjust(toNormalizedSliderPosition: 1)
        let highest = "Medium"
        try assertEffort(highest)
        XCTAssertTrue(app.buttons["conversation.photos"].firstMatch.exists, "Choosing an effort must not close the panel.")
        capture("18-composer-panel")
        closeComposer()
        try assertModel("first", option: "omlx/first", effort: highest)
        // Another model and back: the effort comes back with its model.
        try openModelPicker()
        try tap("models.select.omlx/second")
        try waitForControl(app.buttons["conversation.model.choose"].firstMatch, named: "panel-after-second")
        try tap("conversation.model.choose")
        try tap("models.select.omlx/first")
        try assertEffort(highest)
        closeComposer()
    }

    func testModelPickerAndEffort() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        if let wide = environment["OC_TEST_WIDE"] { XCUIDevice.shared.orientation = wide == "2" ? .landscapeRight : .landscapeLeft }
        defer { if environment["OC_TEST_WIDE"] != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_PAIR", screenshot: "picker-welcome")
        let project = try XCTUnwrap(environment["OC_TEST_PROJECT"])
        let heading = app.buttons["conversation.project"].firstMatch
        if !waitForLabel("Research", on: heading, timeout: 5) {
            let row = app.buttons["session." + project].firstMatch
            if !row.waitForExistence(timeout: 5) { try tap("conversation.sidebar") }
            try tap("session." + project)
            XCTAssertTrue(waitForLabel("Research", on: heading, timeout: 8))
        }
        let closeTasks = app.buttons["tasks.chat.close"].firstMatch
        if closeTasks.exists { closeTasks.tap() }

        try verifyDefaultModelEffortInChatSettings()
        try sendModelCheck("Check the default model with high effort.", reply: "The default model used high effort.")

        try openModelPicker()
        try tap("models.select.omlx/variantless")
        try waitForControl(app.buttons["conversation.model.choose"].firstMatch, named: "variantless-model-menu")
        XCTAssertFalse(app.descendants(matching: .any)["composer.effort"].firstMatch.exists)
        closeComposer()
        try sendModelCheck("Check the model without effort levels.", reply: "The model without effort levels replied.")

        try verifyModelPicker()
        try sendModelCheck("Check the selected model and effort.", reply: "The selected effort was used.")
    }

    private func verifyDefaultModelEffortInChatSettings() throws {
        try tapVisibleButton("conversation.project")
        try reviewOpen("channel.settings.model")
        let chatModel = "channel.settings.chat.model"
        let done = "models.done"
        let original = "OpenCode’s choice"
        try reviewElement(chatModel, value: original)

        // Changing an unrelated model's effort is only a preview until its row is picked.
        try reviewOpen(chatModel)
        try tap("models.effort.omlx/second")
        try tap("models.variant.medium")
        try reviewElement("models.effort.omlx/second", value: "Medium")
        try tap(done)
        try reviewElement(chatModel, value: original)

        try reviewOpen(chatModel)
        try reviewElement("models.select.omlx/settings-default", value: original)
        try tap("models.effort.omlx/settings-default")
        try tap("models.variant.high")
        try reviewElement("models.effort.omlx/settings-default", value: "High")
        try tap(done)
        try reviewElement(chatModel, value: "settings-default · High")
        let finish = app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true", "channel.settings.done")).firstMatch
        try waitForControl(finish, named: "confirmed-chat-effort")
        finish.tap()
        XCTAssertTrue(app.buttons["channel.settings.done"].firstMatch.waitForNonExistence(timeout: 8))
    }

    private func sendModelCheck(_ text: String, reply: String) throws {
        try tap("conversation.composer")
        app.descendants(matching: .any)["conversation.composer"].firstMatch.typeText(text)
        try tap("conversation.send")
        try waitForControl(app.staticTexts[reply].firstMatch, named: "reply-from-selected-model", timeout: 25)
    }

    private var hasWideSidebar: Bool {
        !app.buttons["dock.chat"].firstMatch.exists && app.buttons["sidebar.make"].firstMatch.isHittable
    }

    /// Pass `tapping: false` to read a control rather than press it. The chat kept behind Tasks on
    /// iPhone can lie under a heading, and XCTest then calls the heading unhittable though it is on screen.
    private func taskBoardControl(_ id: String, at offset: CGVector = CGVector(dx: 0.5, dy: 0.5),
                                  forwardWhenMissing: Bool = true, tapping: Bool = true) throws -> XCUIElement {
        let scope = app.buttons["tasks.scope"].firstMatch.frame
        let search = app.textFields["tasks.query"].firstMatch
        let top = search.exists ? search.frame.maxY : scope.maxY
        let list = try XCTUnwrap(app.scrollViews.allElementsBoundByIndex.first { candidate in
            let frame = candidate.frame
            return candidate.isEnabled && !frame.isEmpty && frame.minY >= top - 1
                && frame.minX <= scope.midX && scope.midX < frame.maxX
        }, "Couldn’t find the task list beneath its filters.")
        let control = list.descendants(matching: .any)[id].firstMatch
        // A lazy row can be in the accessibility tree while its tap point is clipped by the list.
        for attempt in 0...6 {
            var viewport = list.frame.intersection(app.frame)
            // Without the hit test, keep the control clear of the composer the list scrolls beneath.
            let composer = app.descendants(matching: .any)["tasks.composer"].firstMatch
            if !tapping, composer.exists {
                viewport.size.height = max(0, min(viewport.maxY, composer.frame.minY) - viewport.minY)
            }
            var forward = forwardWhenMissing
            if control.exists {
                let frame = control.frame
                let point = CGPoint(x: frame.minX + frame.width * offset.dx, y: frame.minY + frame.height * offset.dy)
                if !frame.isEmpty && viewport.insetBy(dx: 3, dy: 3).contains(point) && (!tapping || control.isHittable) {
                    return control
                }
                forward = point.y >= viewport.midY
            }
            guard attempt < 6, !viewport.isEmpty else { break }
            let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: forward ? 0.8 : 0.24))
            let to = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: forward ? 0.24 : 0.8))
            from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        capture("offscreen-" + id)
        XCTFail("Couldn’t bring \(id) into the visible task list.")
        throw Failure.missing
    }

    private func verifyTasks() throws {
        let environment = ProcessInfo.processInfo.environment
        let child = try XCTUnwrap(environment["OC_TEST_CHILD"])
        let waiting = try XCTUnwrap(environment["OC_TEST_WAITING_CHILD"])
        let stopped = try XCTUnwrap(environment["OC_TEST_STOPPED_CHILD"])
        let idle = try XCTUnwrap(environment["OC_TEST_IDLE_CHILDREN"]).split(separator: ",").map(String.init)
        let other = try XCTUnwrap(environment["OC_TEST_OTHER_CHILD"])
        let answer = try XCTUnwrap(environment["OC_TEST_TASK_REPLY"])
        let signIn = try XCTUnwrap(environment["OC_TEST_TASK_LINK"])
        let response = try XCTUnwrap(environment["OC_TEST_TASK_REFERENCE_REPLY"])
        let question = "Which day should the review start?"

        let split = hasWideSidebar
        let card = app.descendants(matching: .any).matching(identifier: "opencode.form")
            .containing(NSPredicate(format: "label == %@", question)).firstMatch
        // A child task's pending question is displayed inline in this channel's chat.
        // The floating pill must give way to that question.
        try waitForVisibleFrame(card, named: "channel-inline-question", timeout: 18)
        XCTAssertTrue(app.staticTexts["Asked by Confirm the launch date"].firstMatch.waitForExistence(timeout: 5),
                      "The channel's chat should name the task that asks.")
        let pill = app.buttons["chat.pin"].firstMatch
        XCTAssertTrue(pill.waitForNonExistence(timeout: 6),
                      "An inline question must hide the floating task pill.")
        // Everything still shows the pill for a question in another project. There,
        // check that its quick view opens and closes without touching the task list.
        if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
        try tap("sidebar.everything")
        let heading = app.buttons["conversation.project"].firstMatch
        XCTAssertTrue(waitForLabel("Everything", on: heading, timeout: 10))
        try waitForControl(pill, named: "task-pill", timeout: 18)
        let listed = app.buttons["tasks.chat.close"].firstMatch.exists
        let pillCenter = pill.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        pillCenter.tap()
        let needs = app.descendants(matching: .any)["needs.list"].firstMatch
        let need = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                    "needs.row.", question)).firstMatch
        XCTAssertTrue(needs.waitForExistence(timeout: 6))
        try waitForVisibleFrame(need, named: "everything-needs-question")
        capture("40-quick-view")
        XCTAssertEqual(app.buttons["tasks.chat.close"].firstMatch.exists, listed)
        pillCenter.tap()
        XCTAssertTrue(needs.waitForNonExistence(timeout: 6))
        let research = app.buttons["session." + (try XCTUnwrap(environment["OC_TEST_PROJECT"]))].firstMatch
        if !research.exists { try tap("conversation.sidebar") }
        XCTAssertTrue(research.waitForExistence(timeout: 8))
        research.tap()
        XCTAssertTrue(waitForLabel("Research", on: heading, timeout: 10))
        try waitForVisibleFrame(card, named: "channel-inline-question-restored", timeout: 18)
        try openTasks()
        if !split {
            try closeTasks()
            try openTasks()
        }
        let dock = app.buttons["dock.tasks"].firstMatch
        let badge = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "\(idle.count + 2) open tasks"), object: dock)
        XCTAssertEqual(XCTWaiter.wait(for: [badge], timeout: 12), .completed,
                       "The badge should include the waiting, stopped, and idle tasks and omit the viewed completed task.")
        try tap("tasks.grouping")
        try tap("Priority")
        let inputGroup = app.buttons["tasks.important"].firstMatch
        try waitForVisibleFrame(inputGroup, named: "tasks.important", timeout: 18)
        XCTAssertTrue(inputGroup.label.contains("2"), inputGroup.label)
        let waitingRows = app.buttons.matching(identifier: "tasks.row." + waiting)
        let waitingRow = waitingRows.firstMatch
        try waitForVisibleFrame(waitingRow, named: "pending-task-row")
        capture("41-needs-input")
        XCTAssertEqual(waitingRows.count, 1)
        let spaceAfterHeading = waitingRow.frame.minY - inputGroup.frame.maxY
        XCTAssertGreaterThanOrEqual(spaceAfterHeading, -1)
        XCTAssertLessThan(spaceAfterHeading, 44, "What needs the owner comes first")
        XCTAssertTrue(waitingRow.label.contains(question), waitingRow.label)
        let waitingOffset = CGVector(dx: 0.30, dy: 0.25)
        let waitingControl = try taskBoardControl("tasks.row." + waiting, at: waitingOffset)
        waitingControl.coordinate(withNormalizedOffset: waitingOffset).tap()
        // The task opens as a page inside the list. Beside a chat, that chat opens with it.
        let title = app.staticTexts["tasks.progress.title"].firstMatch
        try waitForVisibleFrame(title, named: "task-page-heading")
        XCTAssertEqual(title.label, "Confirm the launch date")
        if environment["OC_TEST_WIDE"] == "2" { XCTAssertLessThanOrEqual(waitingRow.frame.maxX, title.frame.minX) }
        XCTAssertFalse(app.buttons["tasks.progress.review"].firstMatch.exists)
        capture("62-task-progress")
        try tapVisibleButton("tasks.progress.bar." + stopped)
        XCTAssertTrue(waitForLabel("Stop the release review", on: title, timeout: 10))
        XCTAssertTrue(app.buttons["tasks.progress.continue"].firstMatch.waitForExistence(timeout: 6))
        try tapVisibleButton("tasks.progress.bar." + waiting)
        XCTAssertTrue(waitForLabel("Confirm the launch date", on: title, timeout: 10))
        try tapVisibleButton("dock.tasks")
        XCTAssertTrue(title.waitForNonExistence(timeout: 8), "Tasks should close the task page without hiding the list.")
        let restoredWaitingRow = try taskBoardControl("tasks.row." + waiting, at: waitingOffset)
        restoredWaitingRow.coordinate(withNormalizedOffset: waitingOffset).tap()
        try waitForVisibleFrame(title, named: "reopened-task-page")
        if !split { try tapVisibleButton("tasks.progress.chat") }
        let taskTitle = app.buttons["chat.task.title"].firstMatch
        try waitForVisibleFrame(taskTitle, named: "pending-task-chat")
        XCTAssertEqual(taskTitle.label, "Confirm the launch date")
        XCTAssertEqual(taskTitle.value as? String, "Task in Research, Needs input")
        // The task's own chat offers its question inline, without another window.
        try waitForVisibleFrame(card, named: "pending-task-decision")
        XCTAssertTrue(card.buttons["opencode.form.submit"].firstMatch.exists)
        XCTAssertTrue(card.buttons["opencode.form.cancel"].firstMatch.isEnabled)
        app.buttons["chat.parent"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(taskTitle.waitForNonExistence(timeout: 8))
        if !split { try tapVisibleButton("tasks.progress.back") }
        XCTAssertTrue(title.waitForNonExistence(timeout: 8))
        try waitForVisibleFrame(waitingRow, named: "pending-task-back-to-board")

        try tap("tasks.grouping")
        try tap("Status")
        let idleGroup = app.descendants(matching: .any)["tasks.idle"].firstMatch
        _ = try taskBoardControl("tasks.idle")
        XCTAssertTrue(idleGroup.label.contains(String(idle.count)))
        XCTAssertLessThanOrEqual(waitingRows.count, 1)
        XCTAssertTrue(app.buttons[split ? "sidebar.make" : "dock.make"].firstMatch.isHittable)
        if split {
            XCTAssertTrue(app.buttons["conversation.project"].firstMatch.isHittable)
            let chat = app.descendants(matching: .any)["conversation.composer"].firstMatch
            XCTAssertTrue(chat.isHittable)
            XCTAssertLessThanOrEqual(chat.frame.maxX, idleGroup.frame.minX)
        }
        capture("37-status-tasks")
        try tap("tasks.grouping")
        try tap("Priority")
        _ = try taskBoardControl("tasks.important", forwardWhenMissing: false)
        let composer = app.descendants(matching:.any)["tasks.composer"].firstMatch
        try waitForControl(composer,named:"task-composer")
        let controls = split ? ["sidebar.make", "dock.tasks", "sidebar.sessions"] : ["dock.chat","dock.tasks","dock.make","dock.computer"]
        for id in controls {
            XCTAssertFalse(composer.frame.intersects(app.buttons[id].firstMatch.frame), "Dock obscured the task composer")
        }
        capture("11-tasks")
        _ = try taskBoardControl("tasks.row." + stopped)
        let canWait = try taskBoardControl("tasks.canWait")
        XCTAssertTrue(canWait.label.contains("\(idle.count)"), "The current project should list every idle child.")
        XCTAssertFalse(app.descendants(matching: .any)["tasks.row." + other].firstMatch.exists)
        _ = try taskBoardControl("tasks.row." + (try XCTUnwrap(idle.first)))
        // Finished work stays folded until it is asked for.
        try taskBoardControl("tasks.resolved").coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        _ = try taskBoardControl("tasks.row." + child)
        capture("35-resolved-tasks")

        let scope = app.buttons["tasks.scope"].firstMatch
        XCTAssertTrue(scope.waitForExistence(timeout: 8))
        XCTAssertTrue(scope.isEnabled && app.frame.contains(scope.frame))
        scope.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try tap("Today")
        try taskBoardControl("tasks.resolved").coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        _ = try taskBoardControl("tasks.row." + child)
        try tapVisibleButton("tasks.search")
        let queryField = app.textFields["tasks.query"].firstMatch
        try waitForVisibleFrame(queryField, named: "tasks.query")
        if !app.keyboards.firstMatch.waitForExistence(timeout: 2) {
            queryField.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        queryField.typeText("Review release notes\n")
        let matching = app.descendants(matching: .any)["tasks.row." + child].firstMatch
        XCTAssertTrue(matching.waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["tasks.canWait"].firstMatch.waitForNonExistence(timeout: 6))
        capture("40-task-search")

        XCUIDevice.shared.press(.home)
        app.activate()
        try waitForVisibleFrame(queryField, named: "task-search-after-activation")
        XCTAssertEqual(queryField.value as? String, "Review release notes")
        let resultOffset = CGVector(dx: 0.45, dy: 0.5)
        let result = try taskBoardControl("tasks.row." + child, at: resultOffset)
        result.coordinate(withNormalizedOffset: resultOffset).tap()
        try waitForVisibleFrame(title, named: "task-search-page")
        try waitForVisibleFrame(app.descendants(matching: .any)["tasks.progress.reply"].firstMatch,
                                named: "task-page-result", timeout: 18)
        capture("63-task-progress-result")
        if !split { try tapVisibleButton("tasks.progress.chat") }
        let preview = app.descendants(matching: .any)["tasks.detail.reply"].firstMatch
        try waitForVisibleFrame(app.buttons["chat.parent"].firstMatch, named: "child-chat-back")
        try waitForVisibleFrame(taskTitle, named: "completed-task-chat")
        XCTAssertEqual(taskTitle.label, "Review release notes")
        XCTAssertFalse(preview.exists, "The card should only open from the title.")
        if !split { XCTAssertFalse(app.buttons["dock.chat"].firstMatch.exists) }
        let reply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", answer)).firstMatch
        let link = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", signIn)).firstMatch
        try waitForVisibleFrame(reply, named: "child-chat-reply", timeout: 15)
        try waitForVisibleFrame(link, named: "child-chat-link")
        capture("36-child-chat")

        try tap("chat.task.title")
        try waitForVisibleFrame(preview, named: "task-details-reply", timeout: 12)
        XCTAssertTrue(preview.label.contains(answer))
        XCTAssertTrue(preview.label.contains(signIn))
        capture("19-task-details")
        try tap("tasks.detail.close")
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        try waitForVisibleFrame(reply, named: "child-chat-after-details")
        try tapVisibleButton("dock.tasks")
        XCTAssertTrue(taskTitle.waitForNonExistence(timeout: 8), "One tap on Tasks should leave the task chat.")
        XCTAssertTrue(title.waitForNonExistence(timeout: 8), "The list should return without the task page.")
        try waitForVisibleFrame(queryField, named: "task-search-restored")
        XCTAssertEqual(queryField.value as? String, "Review release notes")
        if !split { try waitForVisibleFrame(matching, named: "task-row-still-in-place") }
        _ = try taskBoardControl("tasks.row." + child)

        let parentReply = app.staticTexts[response].firstMatch
        if split {
            try waitForVisibleFrame(parentReply, named: "parent-chat-beside-tasks")
            // The button in the header shows whether the panel is open, and hides it.
            let tasks = app.buttons["dock.tasks"].firstMatch
            XCTAssertTrue(tasks.isSelected)
            try tap("dock.tasks")
            XCTAssertTrue(app.buttons["tasks.chat.close"].firstMatch.waitForNonExistence(timeout: 6))
            XCTAssertFalse(tasks.isSelected)
        } else {
            try tap("tasks.chat.close")
        }
        try waitForVisibleFrame(parentReply, named: "parent-chat-after-tasks")
        capture("48-chat-after-tasks")
        let project = app.buttons["conversation.project"].firstMatch
        try waitForControl(project, named: "parent conversation")
        XCTAssertEqual(project.label, "Research")
        let oldThreadButton = app.buttons.matching(NSPredicate(format: "label MATCHES[c] %@", "[0-9]+ threads?( running)?")).firstMatch
        XCTAssertFalse(oldThreadButton.exists, "Task threads should have one entry point in the Tasks tab.")
    }

    func testOpenArtifactSurvivesBackgroundAndRelaunch() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_ARTIFACT_RETURN"] != nil, "Use the isolated artifact return fixture.")
        let wide = fixture["OC_TEST_WIDE"] != nil
        if wide { XCUIDevice.shared.orientation = .landscapeLeft }
        defer { if wide { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_PAIR")
        let sidebar = app.buttons["sidebar.everything"].firstMatch
        let toggle = app.buttons["conversation.sidebar"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in sidebar.exists || toggle.exists }, object: nil)
        guard await XCTWaiter.fulfillment(of: [ready], timeout: 18) == .completed else {
            XCTFail("Couldn’t reach the paired workspace.")
            return
        }
        if !sidebar.exists { try tap("conversation.sidebar") }
        try tap("session." + XCTUnwrap(fixture["OC_TEST_PROJECT"]))
        let card = app.buttons["artifacts.item.Artifacts/Project plan - 123456789a.md"].firstMatch
        let earlier = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "First draft.")).firstMatch
        let source = app.segmentedControls["artifacts.detail.source"].firstMatch.buttons["Source"].firstMatch
        let expand = app.buttons["artifacts.detail.expand"].firstMatch
        let close = app.buttons["artifacts.detail.close"].firstMatch

        func openEarlierFromMake() throws {
            try waitForVisibleFrame(card, named: "artifact from Make")
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            try tap("artifacts.detail.options")
            try tap("Revision 1")
            try waitForVisibleFrame(earlier, named: "earlier artifact version")
            try waitForControl(source, named: "artifact source toggle")
            source.tap()
            if wide {
                try tapVisibleButton("artifacts.detail.expand")
                XCTAssertTrue(waitForLabel("Leave the full window", on: expand, timeout: 8))
            }
        }

        func relaunch(_ name: String) {
            XCTContext.runActivity(named: name) { _ in
                XCUIDevice.shared.press(.home)
                app.terminate()
                app.launchArguments = []
                app.launch()
            }
        }

        func closeAndConfirm() throws {
            // The native toolbar can be visible even when XCTest cannot resolve its default hit point.
            try tapVisibleButton("artifacts.detail.close")
            XCTAssertTrue(close.waitForNonExistence(timeout: 8), "Tapping the visible Close button must dismiss the artifact.")
            try waitForVisibleFrame(card, named: "return to Make")
        }

        try tap(hasWideSidebar ? "sidebar.make" : "dock.make")
        try openEarlierFromMake()
        try closeAndConfirm()
        // Match the cold-start setup without a saved artifact, before attempting to restore one.
        relaunch("Cold start after explicitly closing the artifact")
        XCTAssertTrue(app.buttons["conversation.project"].firstMatch.waitForExistence(timeout: 18))
        XCTAssertFalse(close.exists)
        try tap(hasWideSidebar ? "sidebar.make" : "dock.make")
        try openEarlierFromMake()

        XCUIDevice.shared.press(.home)
        app.activate()
        try waitForVisibleFrame(earlier, named: "earlier version after short background")
        XCTAssertTrue(source.isSelected)

        XCUIDevice.shared.press(.home)
        try await Task.sleep(for: .seconds(25))
        XCTAssertNotEqual(app.state, .notRunning, "This check requires a live background process.")
        app.activate()
        try waitForVisibleFrame(earlier, named: "earlier version after longer background")
        XCTAssertTrue(source.isSelected)

        relaunch("Cold start with an earlier artifact revision open in Source")
        try waitForVisibleFrame(earlier, named: "earlier version after process relaunch", timeout: 18)
        XCTAssertTrue(source.isSelected)
        if wide { XCTAssertTrue(waitForLabel("Leave the full window", on: expand, timeout: 8)) }
        try closeAndConfirm()

        let publication = try XCTUnwrap(fixture["OC_TEST_ARTIFACT"])
        try tapVisibleButton("artifacts.item." + publication)
        let web = app.webViews.firstMatch
        let jump = web.buttons["Jump to reading place"].firstMatch
        try waitForControl(jump, named: "artifact reading link")
        jump.tap()
        let readingPlace = web.staticTexts["Reading place near the end"].firstMatch
        try waitForVisibleFrame(readingPlace, named: "scrolled artifact")
        XCTAssertFalse(jump.isHittable)

        relaunch("Cold start with a scrolled web artifact")
        try waitForVisibleFrame(readingPlace, named: "artifact scroll position after relaunch", timeout: 18)
        XCTAssertFalse(jump.isHittable)
        try closeAndConfirm()

        relaunch("Cold start after closing the restored web artifact")
        XCTAssertTrue(app.buttons["conversation.project"].firstMatch.waitForExistence(timeout: 18))
        XCTAssertFalse(close.exists)
    }

    private func verifyDock() throws {
        let field = app.descendants(matching:.any)["conversation.composer"].firstMatch
        let published = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_ARTIFACT"])
        try verifyTasks()
        let split = hasWideSidebar
        try tap(split ? "sidebar.make" : "dock.make")
        let document = app.buttons["artifacts.item.Artifacts/Project plan - 123456789a.md"].firstMatch
        try waitForVisibleFrame(document, named: "project-artifact", timeout: 18)
        let native = app.buttons["artifacts.item." + published].firstMatch
        try waitForVisibleFrame(native, named: "published-artifact", timeout: 18)
        XCTAssertFalse(app.descendants(matching:.any)["artifacts.error"].firstMatch.exists)
        capture("20-artifacts")
        try tap("artifacts.layout")
        try waitForVisibleFrame(document, named: "artifact-grid")
        // Reaching the layout button can scroll a short window. Bring the first row
        // out from under the pinned controls, as the owner would, before opening it.
        let sort = app.buttons["artifacts.sort"].firstMatch
        for _ in 0..<4 where document.frame.minY < sort.frame.maxY - 1 {
            sort.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1.4))
                .press(forDuration: 0.04, thenDragTo: sort.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 4.5)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        XCTAssertGreaterThanOrEqual(document.frame.minY, sort.frame.maxY - 1, "The first row must be clear of the pinned controls.")
        capture("21-artifacts-grid")
        // Tapping the visible card should open the preview even when XCTest
        // fails to resolve a default hit point inside the nested scroll views.
        document.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let excerpt = app.staticTexts.containing(NSPredicate(format:"label CONTAINS %@", "Plan a release review.")).firstMatch
        XCTAssertTrue(excerpt.waitForExistence(timeout: 10))
        XCTAssertFalse(excerpt.frame.isEmpty)
        XCTAssertTrue(app.frame.intersects(excerpt.frame))
        capture("22-artifact-document")
        try tap("artifacts.detail.options")
        try tap("artifacts.detail.source.show")
        let views = app.segmentedControls["artifacts.detail.source"].firstMatch
        let source = views.buttons["Source"].firstMatch
        try waitForControl(source, named: "source-toggle")
        XCTAssertTrue(source.isSelected)
        views.buttons["Preview"].firstMatch.tap()
        XCTAssertTrue(excerpt.waitForExistence(timeout: 6))
        XCTAssertTrue(views.waitForNonExistence(timeout: 6))
        capture("22-artifact-preview")
        try tap("artifacts.detail.close")
        try tapVisibleButton("artifacts.files")
        try waitForControl(app.descendants(matching:.any)["files.entry.Brief.md"].firstMatch,named:"file-list")
        XCTAssertTrue(app.navigationBars["Files · Research"].firstMatch.exists)
        capture("12-files")
        try tap("files.entry.Brief.md")
        try waitForControl(app.buttons["files.preview.options"].firstMatch,named:"file-options")
        capture("23-file-reader")
        XCTAssertTrue(app.navigationBars["Brief.md"].firstMatch.waitForExistence(timeout: 6))
        try goBack()
        XCTAssertTrue(app.navigationBars["Files · Research"].firstMatch.waitForExistence(timeout: 6))
        try tap("Done")
        try tap(split ? "sidebar.sessions" : "dock.computer")
        try waitForControl(app.buttons["computer.manageServers"].firstMatch,named:"computer-server")
        XCTAssertTrue(app.navigationBars["Computer"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["computer.section"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Threads"].firstMatch.exists)
        capture("13-computer")
        if split {
            try tap("session." + XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_PROJECT"]))
        } else {
            try tap("dock.chat")
        }
        XCTAssertTrue(app.buttons["computer.manageServers"].firstMatch.waitForNonExistence(timeout: 8))
        try waitForControl(field, named: "conversation-after-sessions", timeout: 8)
    }

    private func verifyTranscriptTaskReferences() throws {
        let fixture = ProcessInfo.processInfo.environment
        let response = try XCTUnwrap(fixture["OC_TEST_TASK_REFERENCE_REPLY"])
        let answer = try XCTUnwrap(fixture["OC_TEST_TASK_REPLY"])

        // A finished task has no line of its own between the messages.
        let lines = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                     "message.tasks.", "Review release notes"))
        let incoming = app.staticTexts[response].firstMatch
        let parentTitle = app.buttons["conversation.project"].firstMatch

        func verifyChildNavigation(_ link: XCUIElement) throws {
            link.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            try waitForControl(app.buttons["chat.parent"].firstMatch, named: "task-reference-child")
            let childReply = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", answer)).firstMatch
            try waitForVisibleFrame(childReply, named: "task-reference-child-reply")
            let back = app.buttons["chat.parent"].firstMatch
            back.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            guard back.waitForNonExistence(timeout: 5) else {
                capture("missed-task-back")
                XCTFail("Back left the task on screen")
                throw Failure.missing
            }
            try waitForVisibleFrame(parentTitle, named: "task-reference-parent")
            XCTAssertEqual(parentTitle.label, "Research")
        }

        try waitForVisibleFrame(incoming, named: "task-reference-parent-reply", timeout: 18)
        let report = lines.element(boundBy: max(0, lines.count - 1))
        try waitForVisibleFrame(report, named: "task-reference-report")
        capture("44-task-reference")
        let reportGap = incoming.frame.minY - report.frame.maxY
        XCTAssertGreaterThanOrEqual(reportGap, -10, "The task belongs above the assistant’s reply.")
        XCTAssertLessThan(reportGap, 52, "The task should be next to its reply.")
        try verifyChildNavigation(report)
        try waitForVisibleFrame(incoming, named: "task-reference-returned-reply")
        capture("47-back-to-reply")
        try waitForVisibleFrame(report, named: "task-reference-before-reopening")
        report.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let taskTitle = app.buttons["chat.task.title"].firstMatch
        try waitForVisibleFrame(taskTitle, named: "task-reference-reopened")
        try tapVisibleButton("dock.tasks")
        XCTAssertTrue(taskTitle.waitForNonExistence(timeout: 8), "Tasks should also leave a task opened from a chat link.")
        try waitForVisibleFrame(app.buttons["tasks.chat.close"].firstMatch, named: "task-reference-back-to-board")
        try tapVisibleButton("tasks.chat.close")
        if app.buttons["conversation.latest"].firstMatch.exists { try tap("conversation.latest") }
        try waitForVisibleFrame(incoming, named: "task-reference-preserved-reply")
    }

    private func verifySettingsHome() throws {
        try tapVisibleButton("conversation.settings")
        let models = app.buttons["settings.models"].firstMatch
        try waitForControl(models, named: "settings-models")
        let label = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS[c] %@ OR value CONTAINS[c] %@", "first", "first"), object: models)
        if XCTWaiter.wait(for: [label], timeout: 14) != .completed {
            capture("missing-default")
            XCTFail("The Settings model row did not show OpenCode’s default.")
        }
        XCTAssertFalse(app.descendants(matching: .any)["settings.project.work"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Threads"].firstMatch.exists)
        capture("24-settings-home")
        models.tap()
        XCTAssertTrue(app.staticTexts["Default coordinator"].firstMatch.waitForExistence(timeout: 10))
        let defaultAgent = app.descendants(matching: .any)["models.settings.agent"].firstMatch
        let defaultModel = app.buttons["models.settings.default"].firstMatch
        try waitForControl(defaultAgent, named: "server-default-agent")
        try waitForControl(defaultModel, named: "server-default")
        XCTAssertLessThan(defaultAgent.frame.minY, defaultModel.frame.minY)
        XCTAssertTrue((defaultModel.value as? String)?.localizedCaseInsensitiveContains("first") == true)
        capture("25-model-default")
        try leaveSettingsPage()
        let general = try revealSettingsButton("settings.device.general")
        general.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["General"].firstMatch.waitForExistence(timeout: 8))
        try waitForControl(app.textFields["settings.ownerName"].firstMatch, named: "greeting name")
        try waitForControl(app.descendants(matching: .any)["settings.defaultTab"].firstMatch, named: "start screen")
        try leaveSettingsPage()
        let appearance = try revealSettingsButton("settings.general")
        appearance.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["Appearance"].firstMatch.waitForExistence(timeout: 8))
        try waitForControl(app.descendants(matching: .any)["settings.appearance"].firstMatch, named: "appearance")
        XCTAssertFalse(app.descendants(matching: .any)["settings.defaultTab"].firstMatch.exists)
        capture("26-appearance")
        try leaveSettingsPage()
        let search = app.textFields["settings.search"].firstMatch
        try revealSettingsControl(search, named: "settings-search")
        search.tap()
        search.typeText("text size\n")
        let codeSizeHit = try revealSettingsButton("settings.hit.Appearance, Code/Code size")
        codeSizeHit.tap()
        try waitForVisibleFrame(app.sliders["settings.codeSize"].firstMatch, named: "old text-size search destination")
        try leaveSettingsPage()
        try tap("settings.search.clear")
        let lost = try revealSettingsButton("settings.security.lost-device")
        lost.tap()
        XCTAssertTrue(app.staticTexts["Stop alerts to a device"].firstMatch.waitForExistence(timeout: 8))
        try leaveSettingsPage()
    }

    private func verifyTerminal() throws {
        try tapComposerControl("conversation.terminal")
        let connected = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label == %@", "opencode.terminal.status", "Shell connected")
        ).firstMatch
        if !connected.waitForExistence(timeout: 18) {
            capture("missing-connected-terminal")
            XCTFail("OpenCode did not connect the terminal.")
        }
        // Closing the screen leaves the shell running, and opening it again returns to that shell.
        try tap("opencode.terminal.dismiss")
        XCTAssertTrue(connected.waitForNonExistence(timeout: 8))
        try tapComposerControl("conversation.terminal")
        XCTAssertTrue(connected.waitForExistence(timeout: 18))
        capture("28-terminal-live")
        let keyboard = app.buttons["opencode.terminal.keyboard"].firstMatch
        try tap("opencode.terminal.keyboard")
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Hide keyboard"), object: keyboard)
        if XCTWaiter.wait(for: [focused], timeout: 6) != .completed {
            capture("missing-keyboard")
            XCTFail("The terminal keyboard button didn’t focus the shell.")
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        // Press the actual software keys. The responder feeds xterm and has no
        // editable draft to expose to the accessibility tree.
        let keys = app.keyboards.firstMatch
        for key in ["p", "w", "d"] { keys.keys[key].firstMatch.tap() }
        keys.buttons["Return"].firstMatch.tap()
        capture("29-terminal-keyboard")
        // A trip to the Home Screen returns to the same live shell.
        // The Duo simulator ignores the Home button, so leave through Settings there.
        XCUIDevice.shared.press(.home)
        if !app.wait(for: .runningBackground, timeout: 8) {
            XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
        }
        app.activate()
        XCTAssertTrue(connected.waitForExistence(timeout: 18))
        if !keys.waitForExistence(timeout: 2) { try tap("opencode.terminal.keyboard") }
        XCTAssertTrue(keys.waitForExistence(timeout: 6))
        try tap("opencode.terminal.keyboard")
        XCTAssertTrue(keys.waitForNonExistence(timeout: 6))
        try tap("opencode.terminal.keyboard")
        XCTAssertTrue(keys.waitForExistence(timeout: 6))
        for key in ["e", "x", "i", "t"] { keys.keys[key].firstMatch.tap() }
        keys.buttons["Return"].firstMatch.tap()
        XCTAssertTrue(connected.waitForNonExistence(timeout: 8))
        let exit = app.staticTexts["Shell exited (0)."].firstMatch
        if !exit.waitForExistence(timeout: 8) {
            capture("missing-shell-exit")
            XCTFail("The software keyboard did not exit the project shell successfully.")
        }
        XCTAssertTrue(app.buttons["opencode.terminal.open"].firstMatch.isHittable)
        try tap("opencode.terminal.shells")
        try tap("opencode.terminal.ssh")
        try waitForControl(app.textFields["opencode.terminal.ssh-host"].firstMatch, named: "ssh-host")
        capture("30-ssh-destination")
        try tap("Cancel")
        try tap("opencode.terminal.dismiss")
    }

    func testTaskComposerReturnsToNormalDynamicType() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["OC_TEST_TASK_TYPE_PAIR"] != nil, "Use the isolated iPad text-size fixture.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let control = try XCTUnwrap(URL(string: try XCTUnwrap(env["OC_TEST_TASK_TYPE_CONTROL"])))
        XCTAssertEqual(control.scheme, "http")
        XCTAssertEqual(control.host, "127.0.0.1")

        func setSize(_ size: String) async throws {
            var request = URLRequest(url: control.appendingPathComponent(size))
            request.httpMethod = "POST"
            request.timeoutInterval = 12
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
        }

        try await setSize("large")
        try launchAndPair("OC_TEST_TASK_TYPE_PAIR")
        try waitForControl(app.buttons["conversation.project"].firstMatch, named: "fixture project", timeout: 18)
        try openTasks()
        let field = app.descendants(matching: .any)["tasks.composer"].firstMatch
        let close = app.buttons["tasks.chat.close"].firstMatch
        try waitForVisibleFrame(field, named: "Add a task", timeout: 15)
        XCTAssertGreaterThan(close.frame.minX, app.frame.midX, "Expected the wide Tasks pane.")
        let normal = field.frame.height
        XCTAssertGreaterThan(normal, 0)
        capture("task-composer-normal-before")

        try await setSize("accessibility-extra-extra-extra-large")
        let grew = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            field.exists && field.frame.height > normal + 2
        }, object: nil)
        let enlarged = await XCTWaiter.fulfillment(of: [grew], timeout: 8)
        capture("task-composer-largest")
        guard field.exists else {
            XCTFail("The Tasks panel did not keep the composer visible at the largest text size.")
            return
        }
        XCTAssertGreaterThan(close.frame.minX, app.frame.midX)
        XCTAssertEqual(enlarged, .completed,
                       "Largest size did not make the composer taller (normal \(normal), largest \(field.frame.height)).")
        let largest = field.frame.height

        try await setSize("large")
        let shrank = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            field.exists && abs(field.frame.height - normal) <= 1
        }, object: nil)
        let recovered = await XCTWaiter.fulfillment(of: [shrank], timeout: 8)
        let final = field.frame.height
        capture("task-composer-normal-after")
        print("Task composer height (points): \(normal) → \(largest) → \(final)")
        XCTAssertEqual(recovered, .completed,
                       "Without editing or relaunching, expected height \(normal) again; was \(largest) at maximum and \(final) after returning.")
        XCTAssertEqual(final, normal, accuracy: 1)
        XCTAssertGreaterThan(close.frame.minX, app.frame.midX)
    }

    func testTasksReturnsToListAndKeepsRunningTaskDraft() async throws {
        continueAfterFailure = false
        let env = ProcessInfo.processInfo.environment
        let child = try XCTUnwrap(env["OC_TEST_TASKS_RETURN_CHILD"])
        let appearance = try XCTUnwrap(URLComponents(string: try XCTUnwrap(env["OC_TEST_TASKS_RETURN_APPEARANCE"])))
        guard appearance.scheme == "http", appearance.host == "127.0.0.1", appearance.port != nil,
              appearance.user == nil, appearance.password == nil, appearance.query == nil, appearance.fragment == nil,
              appearance.path.range(of: #"^/fixture-tasks-return/[a-f0-9]{32}/dark$"#, options: .regularExpression) != nil,
              let dark = appearance.url else { throw Failure.missing }
        try launchAndPair("OC_TEST_TASKS_RETURN_PAIR", arguments: ["-unbound.appearance", "0"], verifyDisplayedAddress: true)
        try waitForVisibleFrame(app.buttons["conversation.project"].firstMatch, named: "ordinary chat")

        let rowID = "tasks.row." + child
        let progress = app.staticTexts["tasks.progress.title"].firstMatch
        let chat = app.buttons["chat.task.title"].firstMatch
        // The parent chat stays mounted. Its disabled "Message" field has the same identifier.
        let taskComposers = app.textFields.matching(NSPredicate(format: "identifier == %@ AND enabled == true",
                                                                 "conversation.composer"))
        let composer = taskComposers.firstMatch
        let draft = "Keep this task draft"

        func enabledButton(_ id: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier == %@ AND enabled == true", id)).firstMatch
        }

        func tapEnabledButton(_ id: String) throws {
            let button = enabledButton(id)
            try waitForVisibleFrame(button, named: id)
            XCTAssertTrue(app.frame.contains(button.frame), "The active \(id) must be on screen.")
            button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }

        func openPage() throws {
            // This fixture has one visible row. Tap its frame: the compact layout
            // can expose the row without supplying XCTest's default hit point.
            try tapEnabledButton(rowID)
            try waitForVisibleFrame(progress, named: "running task page")
            XCTAssertEqual(progress.label, "Check the release notes")
        }

        func returnToList() throws {
            try tapEnabledButton("dock.tasks")
            XCTAssertTrue(progress.waitForNonExistence(timeout: 8), "The Tasks button should close the task page.")
            XCTAssertTrue(chat.waitForNonExistence(timeout: 8), "The Tasks button should close the task chat.")
            try waitForVisibleFrame(enabledButton("tasks.chat.close"), named: "returned Tasks list")
            try waitForVisibleFrame(enabledButton(rowID), named: "running task still on the list")
        }

        try tapEnabledButton("dock.tasks")
        try waitForVisibleFrame(enabledButton("tasks.chat.close"), named: "Tasks from an ordinary chat")
        try openPage()
        try returnToList()
        capture("50-tasks-return-light")

        var appearanceRequest = URLRequest(url: dark, timeoutInterval: 12)
        appearanceRequest.httpMethod = "POST"
        let (_, response) = try await URLSession.shared.data(for: appearanceRequest)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "The leased simulator should be in dark mode.")
        try openPage()
        try tapEnabledButton("tasks.progress.chat")
        try waitForVisibleFrame(chat, named: "running task chat")
        try waitForVisibleFrame(composer, named: "enabled task reply field")
        XCTAssertEqual(taskComposers.count, 1)
        // With room for the task beside its chat, the box says who it writes to.
        XCTAssertTrue(["Add a reply", "Message this task"].contains(composer.placeholderValue ?? ""))
        composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        composer.typeText(draft)
        XCTAssertEqual(composer.value as? String, draft)
        try returnToList()
        capture("51-tasks-return-dark")

        try openPage()
        try tapEnabledButton("tasks.progress.chat")
        try waitForVisibleFrame(chat, named: "reopened running task chat")
        try waitForVisibleFrame(composer, named: "restored task composer")
        XCTAssertEqual(taskComposers.count, 1)
        XCTAssertEqual(composer.value as? String, draft, "Returning to Tasks should preserve unsent text.")
    }

    func testPublishedArtifactAudioPlayback() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_AUDIO_PAIR"] != nil, "Use the isolated artifact audio fixture.")
        continueAfterFailure = false
        let artifact = try XCTUnwrap(fixture["OC_TEST_AUDIO_ARTIFACT"])
        let root = try XCTUnwrap(fixture["OC_TEST_AUDIO_ROOT"])
        try launchAndPair("OC_TEST_AUDIO_PAIR", pasteLink: true)

        let row = app.buttons["session." + root].firstMatch
        let sidebar = app.buttons["conversation.sidebar"].firstMatch
        let canSelect = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in row.exists || sidebar.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [canSelect], timeout: 18), .completed)
        if !row.exists { try tap("conversation.sidebar") }
        try tap("session." + root)
        try tap(hasWideSidebar ? "sidebar.make" : "dock.make")

        let card = app.buttons["artifacts.item." + artifact].firstMatch
        let web = app.webViews.containing(.button, identifier: "Play oscillator").firstMatch
        func openPage() throws {
            try waitForVisibleFrame(card, named: "audio artifact", timeout: 18)
            card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(web.staticTexts["Audio is waiting for Play"].firstMatch.waitForExistence(timeout: 20),
                          web.debugDescription)
        }
        func press(_ title: String) {
            let button = web.buttons[title].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 15), title)
            for _ in 0..<4 where !button.isHittable { web.swipeUp(velocity: .slow) }
            XCTAssertTrue(button.isHittable, title)
            button.tap()
        }
        func proof(_ text: String) {
            let state = web.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@ OR value == %@", text, text)).firstMatch
            XCTAssertTrue(state.waitForExistence(timeout: 20), web.debugDescription)
        }

        try openPage()
        press("Play MP3")
        proof("MP3 playback advanced")
        proof("Audio session: playback")
        press("Play M4A")
        proof("M4A playback advanced")
        press("Play WAV")
        proof("WAV playback advanced")
        press("Seek to 3:19")
        proof("WAV playback advanced past 3:19")
        press("Play oscillator")
        proof("tone measured a signal")
        press("Play packed sample")
        proof("packed measured a signal")

        try tap("artifacts.detail.close")
        XCTAssertTrue(web.waitForNonExistence(timeout: 8), "Closing the artifact must remove its player.")
        try openPage()
    }

    func testSharedArtifactAudioInSafari() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_AUDIO_SAFARI"] != nil, "Use the isolated artifact audio Safari rehearsal.")
        continueAfterFailure = false
        let address = try XCTUnwrap(fixture["OC_TEST_AUDIO_SAFARI"].flatMap(URL.init(string:)))
        XCTAssertEqual(address.scheme, "http")
        XCTAssertEqual(address.host(), "127.0.0.1")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        let web = safari.webViews.containing(.button, identifier: "Play oscillator").firstMatch
        var loaded = false
        for _ in 0..<3 where !loaded {
            safari.open(address)
            loaded = web.buttons["Play MP3"].firstMatch.waitForExistence(timeout: 20)
        }
        XCTAssertTrue(loaded, safari.debugDescription)

        func measure(_ title: String, result: String) {
            let button = web.buttons[title].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 15), title)
            for _ in 0..<4 where !button.isHittable { web.swipeUp(velocity: .slow) }
            XCTAssertTrue(button.isHittable, title)
            button.tap()
            let observed = web.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@ OR value == %@", result, result)).firstMatch
            XCTAssertTrue(observed.waitForExistence(timeout: 30), web.debugDescription)
        }

        // MobileSafari accepts navigator.audioSession.type = "playback" but keeps reporting "auto"
        // in the simulator, so the shared link's silent-switch category cannot be checked here.
        measure("Play MP3", result: "MP3 playback advanced")
        measure("Play M4A", result: "M4A playback advanced")
        measure("Play WAV", result: "WAV playback advanced")
        measure("Seek to 3:19", result: "WAV playback advanced past 3:19")
        measure("Play oscillator", result: "tone measured a signal")
        measure("Play packed sample", result: "packed measured a signal")
    }

    func testPublishedArtifactAnswerDrafts() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_ANSWERS_PAIR"] != nil, "Use the isolated --artifact-answers fixture.")
        continueAfterFailure = false
        let artifact = try XCTUnwrap(fixture["OC_TEST_ANSWERS_ARTIFACT"])
        let root = try XCTUnwrap(fixture["OC_TEST_ANSWERS_ROOT"])
        let title = try XCTUnwrap(fixture["OC_TEST_ANSWERS_ROOT_TITLE"])
        let firstAnswer = try XCTUnwrap(fixture["OC_TEST_ANSWERS_FIRST"])
        let secondAnswer = try XCTUnwrap(fixture["OC_TEST_ANSWERS_SECOND"])
        let reply = try XCTUnwrap(fixture["OC_TEST_ANSWERS_REPLY"])
        let entry = try XCTUnwrap(fixture["OC_TEST_ANSWERS_ENTRY"])
        let linkLabel = try XCTUnwrap(fixture["OC_TEST_ANSWERS_LINK"])

        try launchAndPair("OC_TEST_ANSWERS_PAIR")
        let rootRow = app.buttons["session." + root].firstMatch
        let sidebar = app.buttons["conversation.sidebar"].firstMatch
        let canSelect = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in rootRow.exists || sidebar.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [canSelect], timeout: 18), .completed)
        if !rootRow.exists { try tap("conversation.sidebar") }
        try tap("session." + root)
        let project = app.buttons["conversation.project"].firstMatch
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", title), object: project)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 18), .completed)
        if entry == "make" { try tap(hasWideSidebar ? "sidebar.make" : "dock.make") }

        let card = app.buttons[(entry == "make" ? "artifacts.item." : "message.artifact.") + artifact].firstMatch
        let close = app.buttons["artifacts.detail.close"].firstMatch
        let web = app.webViews.containing(.button, identifier: "Reload form").firstMatch
        let saved = web.staticTexts["Draft saved"].firstMatch

        func openForm() throws {
            if entry == "link" {
                let link = app.links[linkLabel].firstMatch
                let label = app.staticTexts[linkLabel].firstMatch
                let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in link.exists || label.exists }, object: nil)
                XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 18), .completed)
                let target = link.exists ? link : label
                try waitForVisibleFrame(target, named: "artifact reader link")
                target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else {
                try waitForVisibleFrame(card, named: "published-answers-artifact", timeout: 18)
                if entry == "card" {
                    let interactive = XCTNSPredicateExpectation(
                        predicate: NSPredicate(format: "value == %@", "Interactive page"), object: card)
                    XCTAssertEqual(XCTWaiter.wait(for: [interactive], timeout: 15), .completed)
                }
                card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            XCTAssertTrue(web.staticTexts["Answer form ready"].firstMatch.waitForExistence(timeout: 15), web.debugDescription)
        }

        func check(_ position: String, _ answer: String = "not chosen") {
            XCTAssertTrue(web.staticTexts["\(position) answer: \(answer)"].firstMatch.waitForExistence(timeout: 8))
        }

        func choose(_ text: String, at position: String) throws {
            let choice = web.buttons[text].firstMatch
            try waitForControl(choice, named: text)
            choice.tap()
            XCTAssertTrue(saved.waitForExistence(timeout: 8), web.debugDescription)
            check(position, text)
        }

        func closeForm() throws {
            try tap("artifacts.detail.close")
            XCTAssertTrue(close.waitForNonExistence(timeout: 8))
            XCTAssertTrue(web.waitForNonExistence(timeout: 8))
        }

        try openForm()
        check("First")
        try choose(firstAnswer, at: "First")
        try closeForm()
        try openForm()
        check("First", firstAnswer)
        check("Second")

        try choose(secondAnswer, at: "Second")
        let reload = web.buttons["Reload form"].firstMatch
        try waitForControl(reload, named: "reload form")
        reload.tap()
        XCTAssertTrue(web.staticTexts["Answer form reloaded"].firstMatch.waitForExistence(timeout: 15), web.debugDescription)
        check("First", firstAnswer)
        check("Second", secondAnswer)

        let send = app.buttons["artifacts.answers.send"].firstMatch
        try waitForControl(send, named: "native send answers")
        XCTAssertEqual(send.label, "Send")
        let summary = app.buttons["artifacts.answers.summary"].firstMatch
        try waitForControl(summary, named: "native answer summary")
        XCTAssertEqual(summary.label, "2 answers")
        summary.tap()
        let listSend = app.buttons["artifacts.answers.list.send"].firstMatch
        try waitForControl(listSend, named: "send answers from the opened list")
        XCTAssertTrue(app.staticTexts[firstAnswer].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[secondAnswer].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["My answers to the artifact"].exists)
        listSend.tap()
        let sent = app.descendants(matching: .any)["artifacts.answers.sent"].firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 15))
        XCTAssertEqual(sent.label, "Answers sent")

        try closeForm()
        if entry == "make", !hasWideSidebar { try tap("dock.chat") }
        try waitForVisibleFrame(project, named: "answers-root-after-send")
        XCTAssertEqual(project.label, title)
        XCTAssertTrue(app.staticTexts[reply].firstMatch.waitForExistence(timeout: 18))
        for answer in [firstAnswer, secondAnswer] {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", answer))
                .firstMatch.waitForExistence(timeout: 8))
        }
    }

    func testScheduledWaitingTasks() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_WAITING_PAIR"] != nil, "Use the isolated Waiting Tasks fixture.")
        continueAfterFailure = false
        let tablet = fixture["OC_TEST_WIDE"] == "1"
        XCUIDevice.shared.orientation = .portrait
        defer { if tablet { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_WAITING_PAIR", arguments: ["-unbound.appearance", "0"],
                          verifyDisplayedAddress: true, pasteLink: !tablet)
        if tablet { XCUIDevice.shared.orientation = .landscapeLeft }
        let title = app.buttons["conversation.project"].firstMatch
        try waitForVisibleFrame(title, named: "paired fixture conversation", timeout: 18)
        capture("waiting-paired-layout")
        if tablet {
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            XCTAssertTrue(hasWideSidebar, "Exercise the landscape iPad’s docked layout.")
        }
        func select(_ key: String, title expected: String) throws {
            let id = "session." + (try XCTUnwrap(fixture[key]))
            let row = app.buttons[id].firstMatch
            if !row.exists || !row.isHittable { try tap("conversation.sidebar") }
            try tap(id)
            XCTAssertTrue(waitForLabel(expected, on: title, timeout: 10), "Could not open \(expected).")
        }

        func captureWaiting(_ name: String) {
            capture(name)
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = name + "-ax"
            tree.lifetime = .keepAlways
            add(tree)
        }

        func tabletFrames() throws -> (panel: CGRect, composer: CGRect, list: CGRect) {
            let panel = app.descendants(matching: .any)["tasks.panel"].firstMatch
            let composer = panel.descendants(matching: .any)["tasks.composer"].firstMatch
            try waitForVisibleFrame(composer, named: "iPad task composer", timeout: 10)
            let filter = panel.buttons["tasks.scope"].firstMatch.frame
            let list = try XCTUnwrap(panel.scrollViews.allElementsBoundByIndex.first {
                $0.frame.minY >= filter.maxY - 1 && $0.frame.minX <= filter.midX && filter.midX < $0.frame.maxX
            }, "Couldn’t find the docked task list beneath its filters.")
            return (panel.frame, composer.frame, list.frame)
        }

        if tablet {
            try select("OC_TEST_WAITING_ONLY", title: "Waiting review")
            try openTasks()
            captureWaiting("waiting-cold-board")
            let cold = try tabletFrames()
            print("WAITING TASKS cold pairing: panel-to-composer gap=\(cold.panel.maxY - cold.composer.maxY) pt")
            let coldFrames = "panel=\(cold.panel), composer=\(cold.composer), list=\(cold.list)"
            XCTAssertFalse(app.keyboards.firstMatch.exists,
                           "The unfocused cold task board must not have a software keyboard. \(coldFrames)")
            XCTAssertLessThanOrEqual(cold.panel.maxY - cold.composer.maxY, 64,
                                     "The first cold pairing must keep the composer at the bottom of the docked task panel. \(coldFrames)")

            // Pairing is fixture setup. Check Waiting in the landscape layout
            // reached by opening the app with that already saved connection.
            app.terminate()
            app.launchArguments = []
            app.launch()
            try waitForVisibleFrame(title, named: "restored fixture conversation", timeout: 18)
            capture("waiting-saved-paired-layout")
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            XCTAssertTrue(hasWideSidebar)
            XCTAssertFalse(app.secureTextFields["server.link"].firstMatch.exists, "Restore without pairing again.")
        }

        try select("OC_TEST_WAITING_ONLY", title: "Waiting review")
        let pill = app.buttons["chat.pin"].firstMatch
        try waitForVisibleFrame(pill, named: "waiting fallback pill", timeout: 18)
        let showsWaitingCount = waitForLabel("3 waiting", on: pill, timeout: 12)
        captureWaiting("waiting-pill")
        XCTAssertTrue(showsWaitingCount)

        try select("OC_TEST_WAITING_WORKING_ONLY", title: "Working review")
        let showsWorkingCount = waitForLabel("1 working", on: pill, timeout: 10)
        captureWaiting("working-pill")
        XCTAssertTrue(showsWorkingCount, "A scheduled task must not increase the live Working count.")

        try select("OC_TEST_WAITING_MIXED", title: "Release review")
        let question = app.staticTexts["Which day should the review start?"].firstMatch
        try waitForVisibleFrame(question, named: "open decision heading", timeout: 18)
        let hidesPill = pill.waitForNonExistence(timeout: 8)
        captureWaiting("waiting-question")
        XCTAssertTrue(hidesPill, "The passive task pill must not cover the open question.")
        try openTasks()
        let groupsByStatus = waitForLabel("Group tasks by Status", on: app.buttons["tasks.grouping"].firstMatch, timeout: 8)
        captureWaiting("waiting-board-before-scroll")
        XCTAssertTrue(groupsByStatus)

        func checkTabletComposer() throws {
            guard tablet else { return }
            let bounds = try tabletFrames()
            let frames = "window=\(app.frame), panel=\(bounds.panel), composer=\(bounds.composer), list=\(bounds.list)"
            print("WAITING TASKS layout: \(frames)")
            XCTAssertFalse(app.keyboards.firstMatch.exists, "The unfocused task board must not have a software keyboard. \(frames)")
            XCTAssertLessThanOrEqual(bounds.panel.maxY - bounds.composer.maxY, 64,
                                     "The unfocused composer must stay at the bottom of the docked task panel. \(frames)")
        }

        try checkTabletComposer()
        // Read the headings in scroll order; the list can virtualize those
        // above the viewport when the accessibility size is active.
        var previous: XCUIElement?
        for (heading, label, key) in [
            ("input", "Needs input", "OC_TEST_WAITING_INPUT"),
            ("review", "Ready for review", "OC_TEST_WAITING_REVIEW"),
            ("working", "Working", "OC_TEST_WAITING_WORKING"),
        ] {
            let group = try taskBoardControl("tasks." + heading, tapping: false)
            capture("waiting-heading-" + heading)
            XCTAssertEqual(group.label, label + " · 1")
            if let previous, previous.exists { XCTAssertLessThan(previous.frame.minY, group.frame.minY) }
            let row = try taskBoardControl("tasks.row." + (try XCTUnwrap(fixture[key])), tapping: false)
            capture("waiting-row-" + heading)
            if group.exists { XCTAssertGreaterThan(row.frame.minY, group.frame.minY) }
            previous = group
        }
        let waiting = try taskBoardControl("tasks.waiting", tapping: false)
        capture("waiting-heading")
        XCTAssertEqual(waiting.label, "Waiting · 3")
        if let previous, previous.exists { XCTAssertLessThan(previous.frame.minY, waiting.frame.minY) }
        let row = try taskBoardControl("tasks.row." + (try XCTUnwrap(fixture["OC_TEST_WAITING_CHILD"])), tapping: false)
        captureWaiting("waiting-board")
        XCTAssertTrue(row.label.contains("Check the release notes after validation"))
        let seconds = try XCTUnwrap(TimeInterval(fixture["OC_TEST_WAITING_DUE"] ?? ""))
        let due = Date(timeIntervalSince1970: seconds)
        let today = Calendar.autoupdatingCurrent.isDateInToday(due)
        let time = due.formatted(date: .omitted, time: .shortened)
        let day = due.formatted(date: .abbreviated, time: .omitted)
        XCTAssertTrue(row.label.contains(today ? "Continues at \(time)" : "Continues \(day) at \(time)"),
                      "Missing the native schedule time in \(row.label).")
        try checkTabletComposer()
        let ledger = try taskBoardControl("tasks.row." + (try XCTUnwrap(fixture["OC_TEST_WAITING_LEDGER"])), tapping: false)
        capture("waiting-ledger-row")
        XCTAssertTrue(ledger.label.contains("Waits for tonight’s server update"), ledger.label)

        let resolved = try taskBoardControl("tasks.resolved", tapping: false)
        capture("waiting-done-heading")
        XCTAssertEqual(resolved.label, "Done · 1")
        if waiting.exists { XCTAssertLessThan(waiting.frame.minY, resolved.frame.minY) }
        XCTAssertFalse(app.buttons["tasks.row." + (try XCTUnwrap(fixture["OC_TEST_WAITING_DONE"]))].exists,
                       "Finished work should still be folded by default.")

    }

    func testConcurrentTaskBranches() async throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_BRANCH_PAIR"] != nil, "Use the isolated --task-branches fixture.")
        continueAfterFailure = false
        let orientation = fixture["OC_TEST_WIDE"]
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        if phone { XCUIDevice.shared.orientation = .portrait }
        else if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }

        let assistant = try XCTUnwrap(fixture["OC_TEST_BRANCH_ASSISTANT"])
        let children = try XCTUnwrap(fixture["OC_TEST_BRANCH_CHILDREN"]).split(separator: ",").map(String.init)
        XCTAssertEqual(Set(children).count, 3)
        try launchAndPair("OC_TEST_BRANCH_PAIR", verifyDisplayedAddress: true, pasteLink: phone)
        if phone, let orientation {
            XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft
        }
        let title = app.buttons["conversation.project"].firstMatch
        try waitForVisibleFrame(title, named: "task-branches-parent", timeout: 18)
        XCTAssertEqual(title.label, "Release review")
        if orientation != nil {
            XCTAssertGreaterThan(app.frame.width, app.frame.height, "Exercise a sideways window, not just a rotation request.")
        }
        try verifyWorkingPill(children: children)
        if fixture["OC_TEST_CHAT_SWIPES_PAIR"] != nil {
            try verifyHorizontalDragsStayOutOfChat(from: title, app.buttons["chat.pin"].firstMatch)
        }
        try verifyScrollBesideWorkingPill()

        let prose = app.staticTexts[try XCTUnwrap(fixture["OC_TEST_BRANCH_PROSE"])].firstMatch
        let line = app.buttons["message.tasks.\(assistant)-0"].firstMatch
        let handoff = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                       "message.agent.handoff-\(assistant)-")).firstMatch
        let links = children.map { app.buttons["message.task.\(assistant)-0.\($0)"].firstMatch }
        try waitForVisibleFrame(line, named: "task-branches-line")
        XCTAssertEqual(line.label, "3 tasks")
        try waitForVisibleFrame(handoff, named: "task-branches-handoff")
        XCTAssertLessThan(line.frame.minY, handoff.frame.minY, "The tasks belong above the handoff that started them.")
        XCTAssertFalse(prose.exists, "The coordinator’s handoff prose stays folded until opened.")
        XCTAssertTrue(links.allSatisfy { !$0.exists }, "The tasks stay out of the conversation.")
        line.tap()
        for (index, link) in links.enumerated() {
            let working = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Working"), object: link)
            XCTAssertEqual(XCTWaiter.wait(for: [working], timeout: 18), .completed,
                           "Native branch \(index + 1) did not show as working.")
        }
        assertBranchParentHasNoFailure()
        capture("task-branches-working")

        try await releaseTaskBranches(fixture)
        for (index, link) in links.enumerated() {
            let settled = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value IN %@", ["Ready for review", "Done"]), object: link)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 22), .completed,
                           "Native branch \(index + 1) still showed a working state.")
        }
        assertBranchParentHasNoFailure()
        capture("task-branches-settled")

        let first = try XCTUnwrap(links.first)
        try waitForControl(first, named: "settled-task-branch")
        first.tap()
        try waitForVisibleFrame(app.buttons["chat.parent"].firstMatch, named: "settled-task-child", timeout: 12)
        let reply = app.staticTexts[try XCTUnwrap(fixture["OC_TEST_BRANCH_REPLY"])].firstMatch
        try waitForVisibleFrame(reply, named: "settled-task-child-reply")
    }

    private func verifyWorkingPill(children: [String]) throws {
        let pill = app.buttons["chat.pin"].firstMatch
        let quickView = app.descendants(matching: .any)["chat.pin.tasks"].firstMatch
        let task = quickView.buttons.matching(NSPredicate(format: "identifier IN %@", children.map { "chat.pin.task." + $0 })).firstMatch
        try waitForVisibleFrame(pill, named: "three working tasks", timeout: 18)
        XCTAssertEqual(pill.label, "3 working")
        XCTAssertFalse(quickView.exists)

        // Send a physical tap to the window. Neither an AX activation nor
        // XCTest's computed hit point proves that the floating label receives it.
        func tapPoint(_ x: CGFloat, _ y: CGFloat) {
            let window = app.frame
            app.coordinate(withNormalizedOffset: .zero).withOffset(
                CGVector(dx: x - window.minX, dy: y - window.minY)).tap()
        }
        // AX can report the visible face inside the 44-point hit area.
        for verticalEdge in [CGFloat(0), 1, -1] {
            let frame = pill.frame
            let y = frame.midY + verticalEdge * max(21, frame.height / 2 - 1)
            XCTAssertTrue(app.frame.contains(CGPoint(x: frame.midX, y: y)))
            tapPoint(frame.midX, y)
            guard quickView.waitForExistence(timeout: 6) else {
                capture("working-pill-tap-missed")
                XCTFail("A real tap at y=\(y) inside the working pill \(frame) must open its task list.")
                return
            }
            try waitForVisibleFrame(task, named: "working task in the list")
            tapPoint(frame.midX, frame.midY)
            XCTAssertTrue(quickView.waitForNonExistence(timeout: 6), "Tapping outside should close the list.")
        }
    }

    private func verifyHorizontalDragsStayOutOfChat(from controls: XCUIElement...) throws {
        let quote = app.descendants(matching: .any)["conversation.quote"].firstMatch
        let tasks = app.buttons["tasks.chat.close"].firstMatch
        let quickView = app.descendants(matching: .any)["chat.pin.tasks"].firstMatch
        let window = app.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for control in controls {
            try waitForVisibleFrame(control, named: "chat header control")
            let frame = control.frame
            let start = origin.withOffset(CGVector(dx: frame.midX - window.minX, dy: frame.midY - window.minY))
            for endX in [window.minX + 12, window.maxX - 12] {
                XCTAssertGreaterThan(abs(endX - frame.midX), 80, "The drag must be long enough to commit a chat swipe.")
                let end = origin.withOffset(CGVector(dx: endX - window.minX, dy: frame.midY - window.minY))
                start.press(forDuration: 0.04, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.18)
                // The header owns its own interactions. Check the conversation again after
                // dismissing any settings opened by the native header button.
                if control.identifier == "conversation.project", app.navigationBars["Channel settings"].exists {
                    try tapVisibleButton("Done")
                    try waitForVisibleFrame(control, named: "chat header after closing settings")
                }
                XCTAssertFalse(quote.exists, "A drag starting on \(control.identifier) must not quote a message.")
                XCTAssertFalse(tasks.exists, "A drag starting on \(control.identifier) must not open Tasks.")
                XCTAssertFalse(quickView.exists, "A drag starting on \(control.identifier) must not act as a tap.")
            }
        }
    }

    private func verifyScrollBesideWorkingPill() throws {
        let pill = app.buttons["chat.pin"].firstMatch
        let latest = app.buttons["conversation.latest"].firstMatch
        let window = app.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for side in [CGFloat(-1), 1] {
            let frame = pill.frame
            let x = (side < 0 ? frame.minX : frame.maxX) + 12 * side
            let end = frame.midY + 104
            XCTAssertTrue(window.contains(CGPoint(x: x, y: end)))
            XCTAssertFalse(latest.exists, "Start the drag at the end of the transcript.")
            origin.withOffset(CGVector(dx: x - window.minX, dy: frame.midY - window.minY))
                .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x - window.minX, dy: end - window.minY)),
                       withVelocity: .slow, thenHoldForDuration: 0.1)
            XCTAssertTrue(latest.waitForExistence(timeout: 6), "A drag beside the pill must scroll the transcript.")
            try tapVisibleButton("conversation.latest")
            XCTAssertTrue(latest.waitForNonExistence(timeout: 6))
        }
    }

    private func assertBranchParentHasNoFailure() {
        let error = app.buttons.matching(NSPredicate(format: "identifier == %@", "conversation.failure")).firstMatch
        XCTAssertFalse(error.exists, "The native parent transcript shows a failed run.")
    }

    private func releaseTaskBranches(_ fixture: [String: String]) async throws {
        let control = try XCTUnwrap(fixture["OC_TEST_BRANCH_RELEASE"])
        let address = try XCTUnwrap(URLComponents(string: control))
        guard address.scheme == "http", address.host == "127.0.0.1", address.port != nil,
              address.user == nil, address.password == nil, address.query == nil, address.fragment == nil,
              address.path.range(of: #"^/fixture-task-branches/[a-f0-9]{32}/release$"#, options: .regularExpression) != nil,
              let url = address.url else {
            XCTFail("Expected a private loopback task fixture controller.")
            throw Failure.missing
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        let configuration = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "The fixture did not release the native tasks.")
    }

    private func verifyVoiceButtons() throws {
        let mic = app.buttons["conversation.dictation"].firstMatch
        let live = app.buttons["conversation.voice"].firstMatch
        try waitForVisibleFrame(mic, named: "dictation-button")
        try waitForVisibleFrame(live, named: "live-voice-button")
        XCTAssertGreaterThanOrEqual(mic.frame.width, 43)
        XCTAssertGreaterThanOrEqual(live.frame.width, 43)
        XCTAssertLessThanOrEqual(mic.frame.maxX, live.frame.minX + 1)
        XCTAssertEqual(mic.frame.midY, live.frame.midY, accuracy: 2)
        XCTAssertEqual(live.label, "Live voice")
    }

    private func verifyVoiceSetup() throws {
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let project = app.buttons["conversation.project"].firstMatch
        try waitForControl(composer, named: "composer-before-gpt-live")
        XCTAssertTrue(project.exists)
        let scope = project.label
        let draft = composer.value as? String
        XCTAssertTrue(draft == nil || draft == "" || draft == composer.placeholderValue)
        XCTAssertFalse(app.descendants(matching: .any)["conversation.running"].firstMatch.exists)

        try verifyVoiceButtons()
        capture("69-dictation-and-live")
        try tap("conversation.voice")
        let unavailable = app.descendants(matching: .any)["voice.unavailable"].firstMatch
        guard unavailable.waitForExistence(timeout: 20) else {
            capture("missing-gpt-live-availability")
            XCTFail("Live voice did not say that this server has no voice model.")
            throw Failure.missing
        }
        XCTAssertTrue(composer.isHittable, "Live voice must not cover the conversation.")
        XCTAssertTrue(app.buttons["voice.retry"].exists)
        capture("46-gpt-live")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertFalse(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.exists,
                       "Live voice should not request the microphone without a voice model.")

        try tap("voice.close")
        XCTAssertTrue(unavailable.waitForNonExistence(timeout: 8))
        try waitForControl(composer, named: "composer-after-gpt-live")
        XCTAssertEqual(project.label, scope)
        XCTAssertEqual(composer.value as? String, draft)
    }

    private func verifySavedVoiceCaptions() throws {
        let fixture = ProcessInfo.processInfo.environment
        let recap = try XCTUnwrap(fixture["OC_TEST_CAPTION_PROJECT"])
        let research = try XCTUnwrap(fixture["OC_TEST_PROJECT"])
        let userCaption = try XCTUnwrap(fixture["OC_TEST_CAPTION_USER"])
        let assistantCaption = try XCTUnwrap(fixture["OC_TEST_CAPTION_ASSISTANT"])
        let heading = app.buttons["conversation.project"].firstMatch
        let block = app.descendants(matching: .any)["conversation.voice.transcript"].firstMatch
        func select(_ session: String, titled title: String) throws {
            let sidebar = app.buttons["sidebar.new"].firstMatch
            if !sidebar.exists || !sidebar.isHittable { try tap("conversation.sidebar") }
            let row = app.buttons["session." + session].firstMatch
            // The channels precede the projects and can scroll out of compact-height sidebars.
            for _ in 0..<4 where !row.exists || !row.isHittable {
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: title != "Research" ? 0.42 : 0.79))
                let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: title != "Research" ? 0.79 : 0.42))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            try tap("session." + session)
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", title), object: heading)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 8), .completed)
        }
        func caption(_ speaker: String, _ text: String) -> XCUIElement {
            app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", speaker, text)
            ).firstMatch
        }
        func toggle() throws {
            try waitForControl(block, named: "saved-voice-caption-toggle")
            // A disclosure can expose its entire expanded frame to XCTest.
            // Tap within the title row in either state.
            let title = app.staticTexts["Voice call captions"].firstMatch
            if title.exists && title.isHittable {
                title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            } else {
                block.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: min(0.5, 22 / max(1, block.frame.height)))).tap()
            }
        }

        XCTAssertFalse(block.exists, "Research should only display its own saved captions.")
        try select(recap, titled: "Recap")
        try waitForControl(block, named: "saved-voice-captions")
        let user = caption("You", userCaption)
        let assistant = caption("GPT Live", assistantCaption)
        XCTAssertFalse(user.exists || assistant.exists)
        capture("49-gpt-live-captions-collapsed")

        try toggle()
        try waitForVisibleFrame(user, named: "voice-caption-user")
        try waitForVisibleFrame(assistant, named: "voice-caption-assistant")
        XCTAssertFalse(user.label.contains(assistantCaption))
        XCTAssertFalse(assistant.label.contains(userCaption))
        capture("50-gpt-live-captions-expanded")

        try toggle()
        XCTAssertTrue(user.waitForNonExistence(timeout: 6))
        XCTAssertTrue(assistant.waitForNonExistence(timeout: 6))
        XCTAssertTrue(block.exists)
        XCTAssertFalse(app.descendants(matching: .any)["conversation.running"].firstMatch.exists)
        let moved = try XCTUnwrap(fixture["OC_TEST_MOVED_CHANNEL"])
        try select(moved, titled: "Assistant")
        XCTAssertTrue(block.waitForNonExistence(timeout: 6))
        try verifyChatWhileSending()
        let change = app.buttons["conversation.event.location-switched"].firstMatch
        XCTAssertFalse(change.exists)
        try tapVisibleButton("conversation.settings")
        let query = app.textFields["settings.search"].firstMatch
        try waitForControl(query, named: "activity-search")
        query.tap()
        query.typeText("Conversation activity\n")
        let route = try revealSettingsButton("settings.project.activity")
        route.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["Conversation activity"].firstMatch.waitForExistence(timeout: 8))
        try waitForControl(change, named: "folder-change")
        XCTAssertTrue(change.label.contains("Assistant"), "The move must name its destination, even for a UUID folder.")
        capture("51-working-folder")
        change.tap()
        let details = app.descendants(matching: .any)["activity.details"].firstMatch
        XCTAssertTrue(details.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Assistant")).firstMatch.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "msg_")).firstMatch.exists)
        capture("52-working-folder-details")
        change.tap()
        XCTAssertTrue(details.waitForNonExistence(timeout: 6))
        try leaveSettingsPage()
        try tap("Done")
        try select(research, titled: "Research")
        XCTAssertTrue(block.waitForNonExistence(timeout: 6))
    }

    private func assertConversationOnly() {
        for prefix in ["activity.", "conversation.event."] {
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch.exists)
        }
        for label in ["execute", "Reasoning", "Streaming", "Working in OpenCode"] {
            XCTAssertFalse(app.staticTexts[label].firstMatch.exists)
        }
    }

    private func verifyChatWhileSending() throws {
        let previous = app.staticTexts["I’ve prepared the draft."].firstMatch
        try waitForVisibleFrame(previous, named: "last-reply-before-send")
        let question = "How does the draft sound?"
        let field = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try tap("conversation.composer")
        field.typeText(question)
        // Send takes the place of the call, and one tap in the conversation closes the keyboard.
        try waitForVisibleFrame(app.buttons["conversation.send"].firstMatch, named: "send-button")
        XCTAssertFalse(app.buttons["conversation.voice"].firstMatch.exists)
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            previous.tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "A tap in the conversation should close the keyboard.")
            XCTAssertEqual(field.value as? String, question)
        }
        try tap("conversation.send")
        let working = app.descendants(matching: .any)["conversation.running"].firstMatch
        try waitForVisibleFrame(working, named: "working-after-send")
        try waitForVisibleFrame(app.buttons["Stop"].firstMatch, named: "stop-button")
        let sent = app.staticTexts[question].firstMatch
        try waitForVisibleFrame(sent, named: "visible-question")
        XCTAssertTrue(sent.frame.maxY <= field.frame.minY + 5)
        if app.frame.height > 510 { try waitForVisibleFrame(previous, named: "previous-reply-during-send") }
        assertConversationOnly()
        capture("67-waiting-for-reply")
        XCTAssertTrue(working.exists)
        try waitForVisibleFrame(app.staticTexts["It sounds friendly and clear."].firstMatch, named: "delayed-reply", timeout: 24)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", question)).count, 1)
        assertConversationOnly()
        capture("68-delayed-reply")
    }

    func testPictureArrowKeysAndEscape() throws {
        continueAfterFailure = false
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Needs both iPad gallery sizes.")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let fixture = ProcessInfo.processInfo.environment
        let link = try XCTUnwrap(fixture["OC_TEST_GALLERY_PAIR"])
        let origin = try XCTUnwrap(URLComponents(string: link))
        guard origin.scheme == "http", origin.host == "127.0.0.1", origin.port != nil,
              origin.user == nil, origin.password == nil, origin.path.hasPrefix("/auth/connect/"),
              origin.query == nil, origin.fragment == nil else {
            XCTFail("Expected an isolated OpenCode loopback pairing link.")
            throw Failure.missing
        }
        var invitation = URLComponents()
        invitation.scheme = "unbound"
        invitation.host = "pair"
        invitation.fragment = link
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()",
                               "-unbound.setupChecklist.profile", "finished"]
        app.launch()
        app.open(try XCTUnwrap(invitation.url))
        try tap("server.confirm")
        try waitForVisibleFrame(app.buttons["conversation.project"].firstMatch, named: "paired conversation", timeout: 18)
        let sidebar = app.buttons["sidebar.new"].firstMatch
        if !sidebar.exists || !sidebar.isHittable { try tap("conversation.sidebar") }
        let closeTasks = app.buttons["tasks.chat.close"].firstMatch
        if closeTasks.exists, closeTasks.isHittable { try tap("tasks.chat.close") }
        try tap("session." + XCTUnwrap(fixture["OC_TEST_GALLERY_PROJECT"]))

        let viewer = app.descendants(matching: .any)["opened.pictures"].firstMatch
        let expand = app.buttons["artifacts.detail.expand"].firstMatch
        let thumbnail = app.buttons.matching(NSPredicate(format: "label == %@", "Picture 2 of 20")).firstMatch
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        func expect(_ number: Int, _ reason: String) throws {
            let count = viewer.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "\(number) of 20")).firstMatch
            guard count.waitForExistence(timeout: 5) else {
                capture("picture-key-expected-\(number)")
                XCTFail(reason)
                throw Failure.missing
            }
        }
        func openViewer() throws {
            try waitForVisibleFrame(thumbnail, named: "second gallery thumbnail", timeout: 25)
            thumbnail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            try expect(2, "Open the selected picture before testing the keyboard.")
        }
        func key(_ key: XCUIKeyboardKey) { app.typeKey(key, modifierFlags: []) }
        func checkZoomedNavigation(_ layout: String) throws {
            let share = app.buttons["opened.share"].firstMatch
            try waitForVisibleFrame(share, named: "loaded picture")
            let fitted = viewer.screenshot().pngRepresentation
            viewer.pinch(withScale: 2.5, velocity: 2)
            XCTAssertNotEqual(viewer.screenshot().pngRepresentation, fitted, "The picture must be zoomed before testing arrows.")
            key(.rightArrow)
            try expect(3, "Right must advance from a zoomed picture \(layout).")
            key(.leftArrow)
            try expect(2, "Left must return to the fitted picture \(layout).")
            // Cross the middle of the pane so paging does not depend on how fast the synthesized swipe lets go.
            let from = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.50))
            let to = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.50))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .default, thenHoldForDuration: 0.1)
            try expect(3, "A newly selected picture must be fitted so a swipe pages again \(layout).")
        }

        try openViewer()
        XCTAssertGreaterThanOrEqual(viewer.frame.width, app.frame.width - 2)
        key(.rightArrow)
        try expect(3, "Right must advance in the full-window gallery without a tap first.")
        key(.leftArrow)
        try expect(2, "Left must go back in the full-window gallery.")
        try checkZoomedNavigation("in the full window")
        key(.leftArrow)
        try expect(2, "The keyboard must still work after a swipe.")

        // Test side paging independently, even if Escape stops working.
        try tapVisibleButton("artifacts.detail.expand")
        XCTAssertTrue(waitForLabel("Fill the window", on: expand, timeout: 8))
        XCTAssertLessThan(viewer.frame.width, app.frame.width)
        key(.rightArrow)
        try expect(3, "Right must advance in the side gallery without tapping the image.")
        key(.leftArrow)
        try expect(2, "Left must go back in the side gallery.")
        try checkZoomedNavigation("beside the conversation")
        key(.leftArrow)
        try expect(2, "Left must still go back after a swipe in the side gallery.")
        try tapVisibleButton("artifacts.detail.expand")
        XCTAssertTrue(waitForLabel("Leave the full window", on: expand, timeout: 8))

        XCUIDevice.shared.orientation = .portrait
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.app.frame.height > self.app.frame.width
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 8), .completed)
        key(.leftArrow)
        try expect(1, "Left must still go back after rotation.")
        XCUIDevice.shared.press(.home)
        app.activate()
        key(.rightArrow)
        try expect(2, "Right must still advance after returning to the app.")
        func escapeWideGallery() throws {
            XCTAssertTrue(waitForLabel("Leave the full window", on: expand, timeout: 8))
            key(.escape)
            XCTAssertTrue(waitForLabel("Fill the window", on: expand, timeout: 8),
                          "One Escape should narrow the full-window gallery when there is room beside chat.")
            XCTAssertLessThan(viewer.frame.width, app.frame.width)
            try expect(2, "Narrowing the gallery must leave the same picture selected.")
            key(.escape)
            XCTAssertTrue(viewer.waitForNonExistence(timeout: 5), "A second Escape should close the side gallery.")
        }
        let hasSideRoom = expand.exists
        if hasSideRoom {
            try escapeWideGallery()
        } else {
            key(.escape)
            XCTAssertTrue(viewer.waitForNonExistence(timeout: 5), "One Escape should close a gallery with no room beside chat.")
            XCUIDevice.shared.orientation = .landscapeLeft
            try openViewer()
            try escapeWideGallery()
        }

        XCUIDevice.shared.orientation = .landscapeLeft
        try openViewer()
        try tapVisibleButton("artifacts.detail.expand")
        XCTAssertTrue(waitForLabel("Fill the window", on: expand, timeout: 8))
        try tap("conversation.composer")
        composer.typeText("ac")
        key(.leftArrow)
        composer.typeText("b")
        XCTAssertEqual(composer.value as? String, "abc", "The focused message box keeps Left beside a gallery.")
        try expect(2, "Typing in the message box must not change the picture.")
        try tapVisibleButton("artifacts.detail.close")
        XCTAssertTrue(viewer.waitForNonExistence(timeout: 5))
        try tap("conversation.composer")
        app.typeKey("a", modifierFlags: .command)
        composer.typeText("ac")
        key(.leftArrow)
        key(.leftArrow)
        key(.rightArrow)
        composer.typeText("x")
        XCTAssertEqual(composer.value as? String, "axc", "The message box keeps both arrows with the gallery closed.")
        capture("picture-keyboard-gallery-closed")
    }

    func testPicturePagingAndZoom() throws {
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_GALLERY_PAIR")
        try waitForVisibleFrame(app.buttons["conversation.project"].firstMatch, named: "paired conversation", timeout: 18)
        let sidebar = app.buttons["sidebar.new"].firstMatch
        if !sidebar.exists || !sidebar.isHittable { try tap("conversation.sidebar") }
        let closeTasks = app.buttons["tasks.chat.close"].firstMatch
        if closeTasks.exists, closeTasks.isHittable { try tap("tasks.chat.close") }
        let gallery = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_GALLERY_PROJECT"])
        try tap("session." + gallery)
        let input = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let thumbnail = app.buttons.matching(NSPredicate(format: "label == %@", "Picture 2 of 3")).firstMatch
        let viewer = app.descendants(matching: .any)["opened.pictures"].firstMatch
        func assertFullGallery() {
            XCTAssertTrue(viewer.waitForExistence(timeout: 10))
            XCTAssertGreaterThanOrEqual(viewer.frame.width, app.frame.width - 2, "A gallery opens across the full window.")
        }
        func openViewer() throws {
            try waitForVisibleFrame(thumbnail, named: "second gallery thumbnail", timeout: 25)
            thumbnail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            assertFullGallery()
        }

        func closeWithOneTap(_ state: String) throws {
            let close = app.buttons["artifacts.detail.close"].firstMatch
            try waitForVisibleFrame(close, named: "Close " + state)
            let window = app.frame
            let center = CGPoint(x: close.frame.midX, y: close.frame.midY)
            XCTAssertTrue(close.isEnabled && window.contains(center))
            print("Picture viewer Close \(state): center \(center), XCUI hittable \(close.isHittable)")
            // Send exactly one ordinary tap at the on-screen button center,
            // even when XCTest can't infer the toolbar button's hit point.
            let point = app.coordinate(withNormalizedOffset: CGVector(dx: (center.x - window.minX) / window.width,
                                                                       dy: (center.y - window.minY) / window.height))
            point.tap()
            guard viewer.waitForNonExistence(timeout: 5) else {
                capture("gallery-close-failed-" + state)
                XCTFail("The viewer must close after one tap at the center of Close \(state).")
                throw Failure.missing
            }
        }

        func counter(_ value: String) -> XCUIElement {
            viewer.descendants(matching: .any).matching(NSPredicate(format: "label == %@", value)).firstMatch
        }
        let fourth = app.buttons.matching(NSPredicate(format: "label == %@", "Picture 4 of 20")).firstMatch
        try waitForVisibleFrame(fourth, named: "fourth sent picture", timeout: 20)
        XCTAssertTrue(app.buttons["Gallery notes.txt"].firstMatch.exists, "A non-picture keeps a separate file row.")
        // The overflow badge doesn't take over the fourth thumbnail.
        fourth.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25)).tap()
        assertFullGallery()
        XCTAssertTrue(counter("4 of 20").waitForExistence(timeout: 10))
        try closeWithOneTap("after opening the fourth tile")

        try tap("conversation.composer")
        input.typeText("Show the three gallery pictures.")
        try tapVisibleButton("conversation.send")
        try openViewer()
        let first = counter("1 of 3")
        let second = counter("2 of 3")
        let third = counter("3 of 3")
        let share = app.buttons["opened.share"].firstMatch

        // Compare the actual bitmap, not just the selection: a swallowed drag
        // would also leave the counter alone, but wouldn't have panned.
        func centerBitmap() throws -> CGImage {
            // An element's screenshot is already cropped and oriented to the
            // viewer, unlike the raw CGImage of an iPad screen in landscape.
            let image = viewer.screenshot().image
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            let rect = CGRect(origin: .zero, size: image.size)
            let upright = UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in image.draw(in: rect) }
            let bitmap = try XCTUnwrap(upright.cgImage)
            // Include the bands on either side of the center so a centered
            // pinch or vertically scrolling the tall picture changes this sample.
            let area = CGRect(x: CGFloat(bitmap.width) * 0.32, y: CGFloat(bitmap.height) * 0.40,
                              width: CGFloat(bitmap.width) * 0.36, height: CGFloat(bitmap.height) * 0.20).integral
            return try XCTUnwrap(bitmap.cropping(to: area))
        }

        func centerOfPicture() throws -> Data {
            try XCTUnwrap(UIImage(cgImage: centerBitmap()).pngData())
        }

        func centeredBands() throws -> [Int] {
            let bitmap = try centerBitmap()
            return try [0.30, 0.70].map { fraction in
                let area = CGRect(x: Int(Double(bitmap.width) * fraction), y: bitmap.height / 2, width: 1, height: 1)
                let pixel = try XCTUnwrap(bitmap.cropping(to: area))
                let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                       bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let rgb = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
                return try XCTUnwrap((0..<3).max { rgb[$0] < rgb[$1] })
            }
        }

        XCTAssertTrue(second.waitForExistence(timeout: 10), "Open the picture that was tapped.")
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        XCTAssertEqual(try centeredBands(), [1, 2], "The tapped picture has green and blue bands at its center.")

        // The counter alone can say 2 of 3 while the actual page rests halfway
        // between pictures. Compare the selected canvas with the fitted page's
        // position in the stationary viewer, including after a control swipe.
        func checkReleasedDrags(_ layout: String) throws {
            let images = ["Second gallery picture", "Third gallery picture"].map {
                viewer.images[$0].firstMatch
            }
            try waitForVisibleFrame(images[0], named: "fitted second picture")
            let fittedOffset = images[0].frame.minX - viewer.frame.minX
            let fittedWidth = images[0].frame.width
            XCTAssertEqual(fittedOffset, 0, accuracy: 2, "The initial canvas must align with the \(layout) viewport.")
            XCTAssertEqual(fittedWidth, viewer.frame.width, accuracy: 2, "The fitted canvas must span the \(layout) viewport.")

            func aligned(_ context: String) throws {
                var alignedSince: ContinuousClock.Instant?
                let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    let page = third.exists ? 3 : (second.exists ? 2 : 0)
                    guard page != 0 else { alignedSince = nil; return false }
                    let image = images[page - 2]
                    let offset = image.frame.minX - viewer.frame.minX
                    guard image.exists, abs(offset - fittedOffset) <= 2,
                          abs(image.frame.width - fittedWidth) <= 2 else {
                        alignedSince = nil
                        return false
                    }
                    if let alignedSince { return alignedSince.duration(to: .now) >= .milliseconds(300) }
                    alignedSince = .now
                    return false
                }, object: nil)
                let result = XCTWaiter.wait(for: [settled], timeout: 5)
                let page = third.exists ? 3 : (second.exists ? 2 : 0)
                let state = "\(layout), \(context), page \(page), viewer \(viewer.frame)"
                guard page != 0 else {
                    XCTFail("No selected page after \(state)")
                    throw Failure.missing
                }
                let image = images[page - 2]
                XCTAssertEqual(result, .completed, "Pager did not settle aligned: \(state), canvas \(image.frame)")
                XCTAssertEqual(image.frame.minX - viewer.frame.minX, fittedOffset, accuracy: 2,
                               "Released pager must align: \(state), canvas \(image.frame)")
                XCTAssertEqual(image.frame.width, fittedWidth, accuracy: 2,
                               "Selected canvas must retain its width: \(state), canvas \(image.frame)")
            }
            func resetToSecond() throws {
                if third.exists {
                    drag(from: 0.10, to: 0.90)
                    XCTAssertTrue(second.waitForExistence(timeout: 5), "Control swipe returns to page 2 in \(layout).")
                    try aligned("return control")
                }
            }
            func drag(from start: CGFloat, to end: CGFloat) {
                let from = viewer.coordinate(withNormalizedOffset: CGVector(dx: start, dy: 0.50))
                let to = viewer.coordinate(withNormalizedOffset: CGVector(dx: end, dy: 0.50))
                from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
            }

            // A decisive swipe must actually turn the page, rather than making
            // the alignment check pass because all gestures were swallowed.
            drag(from: 0.90, to: 0.10)
            XCTAssertTrue(third.waitForExistence(timeout: 5), "Long control swipe advances to page 3 in \(layout).")
            try aligned("long control")
            try resetToSecond()

            for percent in [30, 48, 52] {
                drag(from: 0.80, to: 0.80 - CGFloat(percent) / 100)
                try aligned("\(percent)% drag")
                try resetToSecond()
            }
        }

        try checkReleasedDrags(UIDevice.current.userInterfaceIdiom == .pad ? "full window" : "compact window")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let expand = app.buttons["artifacts.detail.expand"].firstMatch
            if expand.exists {
                try tapVisibleButton("artifacts.detail.expand")
                XCTAssertTrue(waitForLabel("Fill the window", on: expand, timeout: 8))
                XCTAssertLessThan(viewer.frame.width, app.frame.width, "Exercise the actual side gallery.")
                try checkReleasedDrags("side gallery")
                try tapVisibleButton("artifacts.detail.expand")
                XCTAssertTrue(waitForLabel("Leave the full window", on: expand, timeout: 8))
            } else {
                XCTFail("The iPad regression requires room for the side gallery; run in landscape.")
            }
        }
        try closeWithOneTap("at fit")
        try openViewer()
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        viewer.swipeLeft()
        XCTAssertTrue(third.waitForExistence(timeout: 5), "Swiping a fitted picture must advance to the next picture.")
        XCTAssertFalse(app.buttons["Previous picture"].exists)
        XCTAssertFalse(app.buttons["Next picture"].exists)
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        let fitted = try centerOfPicture()
        XCTAssertEqual(try centeredBands(), [2, 0], "The next picture has blue and red bands at its center.")
        viewer.pinch(withScale: 2.5, velocity: 2)
        let zoomed = try centerOfPicture()
        XCTAssertNotEqual(zoomed, fitted, "A pinch must zoom the bitmap.")
        viewer.swipeRight()
        XCTAssertTrue(third.exists, "A horizontal swipe while zoomed must not page.")
        XCTAssertNotEqual(try centerOfPicture(), zoomed, "A horizontal swipe while zoomed must pan the bitmap.")

        viewer.doubleTap()
        XCTAssertEqual(try centerOfPicture(), fitted, "Double-tapping while zoomed must restore the fitted picture.")
        viewer.swipeRight()
        XCTAssertTrue(second.waitForExistence(timeout: 5), "Swiping should page again after zooming out.")
        capture("picture-gallery")
        viewer.swipeRight()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        let top = try centerOfPicture()
        viewer.swipeUp()
        XCTAssertTrue(first.exists, "Vertically scrolling a tall screenshot must stay on that picture.")
        XCTAssertNotEqual(try centerOfPicture(), top, "A tall screenshot must still scroll vertically at fit.")
        viewer.swipeLeft()
        XCTAssertTrue(second.waitForExistence(timeout: 5), "A tall screenshot must still page horizontally at fit.")
        try closeWithOneTap("after swiping")

        try openViewer()
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        let reopened = try centerOfPicture()
        viewer.pinch(withScale: 2.5, velocity: 2)
        XCTAssertNotEqual(try centerOfPicture(), reopened, "Test Close while the viewer is actually zoomed.")
        try closeWithOneTap("while zoomed")

        try tap("conversation.composer")
        input.typeText("Show the twenty gallery pictures.")
        try tapVisibleButton("conversation.send")
        let more = app.buttons.matching(NSPredicate(format: "label == %@", "16 more pictures"))
        let window = app.frame
        let inView = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            more.allElementsBoundByIndex.contains { window.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [inView], timeout: 25), .completed, "Show the twenty-picture reply inline.")
        let overflow = try XCTUnwrap(more.allElementsBoundByIndex.max { $0.frame.midY < $1.frame.midY })
        try waitForVisibleFrame(overflow, named: "16 more inline pictures", timeout: 25)
        for i in 1...4 {
            let tiles = app.buttons.matching(NSPredicate(format: "label == %@", "Picture \(i) of 20"))
            XCTAssertTrue(tiles.allElementsBoundByIndex.contains { tile in
                tile.frame.midY <= overflow.frame.maxY && tile.frame.midY >= overflow.frame.midY - 240
            }, "Picture \(i) is visible in the reply grid.")
        }
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", "Picture 5 of 20")).firstMatch.exists)
        capture("inline-picture-grid")
        overflow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        assertFullGallery()
        XCTAssertTrue(counter("5 of 20").waitForExistence(timeout: 10), "More opens at the first hidden picture.")
        XCTAssertTrue(app.navigationBars["Gallery picture 5"].firstMatch.exists, "Open the reply gallery, not the sent gallery.")
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        viewer.swipeRight()
        XCTAssertTrue(counter("4 of 20").waitForExistence(timeout: 5), "The viewer also keeps the four visible pictures.")
        try closeWithOneTap("after opening the hidden pictures")

        if !sidebar.exists || !sidebar.isHittable { try tap("conversation.sidebar") }
        let queuedGallery = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_QUEUED_GALLERY"])
        try tap("session." + queuedGallery)
        let queuedMore = app.buttons.matching(NSPredicate(format: "label == %@", "1 more picture")).firstMatch
        try waitForVisibleFrame(queuedMore, named: "one more queued picture", timeout: 20)
        queuedMore.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        assertFullGallery()
        XCTAssertTrue(counter("5 of 5").waitForExistence(timeout: 10), "A queued gallery also opens at the first hidden picture.")
        XCTAssertTrue(share.waitForExistence(timeout: 10))
        try closeWithOneTap("after opening the queued picture")
    }

    func testFirstDayChecklistDismissesAndReopensFromSettings() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_SETTINGS_REVIEW"] == "1", "Requires the isolated Settings review fixture.")
        let appearance = environment["OC_TEST_SETTINGS_THEME"] == "dark" ? 2 : 1
        let textSize = environment["OC_TEST_SETTINGS_SECTION"] == "setup-checklist-large-text"
            ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        let arguments = ["-unbound.appearance", "<integer>\(appearance)</integer>"] + textSize
        if reviewingSettingsOnPad { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_PAIR", arguments: arguments, pasteLink: true, showsFirstDay: true)
        let title = app.staticTexts["setup.checklist.title"].firstMatch
        try waitForVisibleFrame(title, named: "first-day checklist")
        capture("setup-checklist-first-day")
        try tap("setup.checklist.notifications")
        XCTAssertTrue(app.staticTexts["notifications.requires-https"].firstMatch.waitForExistence(timeout: 8))
        try goBack()
        try tap("setup.checklist.dismiss")
        XCTAssertTrue(title.waitForNonExistence(timeout: 8))

        app.terminate()
        app.launchArguments = arguments
        app.launch()
        XCTAssertTrue(app.buttons["conversation.settings"].firstMatch.waitForExistence(timeout: 12))
        XCTAssertFalse(title.exists, "Dismissing the checklist must survive an app relaunch.")

        try tapVisibleButton("conversation.settings")
        try revealSettingsButton("settings.setupChecklist").tap()
        try waitForVisibleFrame(title, named: "reopened checklist")
        try tap("setup.checklist.server")
        XCTAssertTrue(app.buttons["settings.server.list"].firstMatch.waitForExistence(timeout: 8))
    }

    func testVoiceSettingsAndSample() throws {
        continueAfterFailure = false
        try launchAndPair("OC_TEST_PAIR", verifyDisplayedAddress: true)
        try tapVisibleButton("conversation.settings")
        let voice = try revealSettingsButton("settings.voice")
        capture("voice-settings-entry")
        voice.tap()
        let choose = app.buttons["settings.voice.choose"].firstMatch
        try waitForControl(choose, named: "choose-voice")
        XCTAssertTrue(app.descendants(matching: .any)["settings.voice.speed"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["settings.voice.timing"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Changes apply to your next call."].firstMatch.exists)
        capture("voice-settings-page")
        let widgets = app.descendants(matching: .any)["settings.voiceWidgetDestination"].firstMatch
        try waitForControl(widgets, named: "start-voice-in")
        widgets.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 0.5)).tap()
        // The compact native menu reports no XCUI hit point even when its row is visible.
        try tapVisibleButton("Last used for voice", timeout: 5)
        try waitForControl(choose, named: "choose-voice")
        choose.tap()
        let play = app.buttons["settings.voice.sample.cedar"].firstMatch
        try waitForControl(play, named: "play-cedar")
        XCTAssertEqual(play.label, "Play Cedar sample")
        play.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Playing"), object: play)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 2), .completed)
        capture("voice-settings-playing")
        if play.label == "Stop Cedar sample" { play.tap() }
        XCTAssertFalse(app.staticTexts["Sample couldn’t play."].firstMatch.exists)
        XCTAssertTrue(app.buttons["settings.voice.option.marin"].firstMatch.isSelected, "A sample does not change the selected voice.")
        try tap("settings.voice.option.cedar")
        let cedar = app.buttons["settings.voice.option.cedar"].firstMatch
        let chosen = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in cedar.isSelected }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [chosen], timeout: 5), .completed)
        capture("voice-settings-cedar")
    }

    func testVoiceCallFeedbackCanBeTurnedOff() throws {
        continueAfterFailure = false
        try launchAndPair("OC_TEST_PAIR", verifyDisplayedAddress: true)
        try tapVisibleButton("conversation.settings")
        try revealSettingsButton("settings.voice").tap()

        let feedback = app.switches["settings.voice.feedback"].firstMatch
        try revealSettingsControl(feedback, named: "call-feedback")
        XCTAssertEqual(feedback.value as? String, "1")
        capture("voice-call-feedback-on")
        feedback.tap()
        let turnedOff = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: feedback)
        XCTAssertEqual(XCTWaiter.wait(for: [turnedOff], timeout: 5), .completed)
        capture("voice-call-feedback-off")
    }

    func testSplitHidesWidgetSettingsAndKeepsInAppVoice() throws {
        continueAfterFailure = false
        try launchAndPair("OC_TEST_PAIR", arguments: ["-unbound.homeWidgets.details", "YES"],
                          verifyDisplayedAddress: true)
        try tapVisibleButton("conversation.settings")

        let models = app.buttons["settings.models"].firstMatch
        try waitForControl(models, named: "settings-models")
        let general = try revealSettingsButton("settings.device.general")
        general.tap()
        XCTAssertFalse(app.descendants(matching: .any)["settings.homeWidgets.details"].firstMatch.exists)
        try leaveSettingsPage()

        let search = app.textFields["settings.search"].firstMatch
        try revealSettingsControl(search, named: "settings-search")
        search.tap()
        search.typeText("Start voice in\n")
        XCTAssertFalse(app.buttons["settings.general"].firstMatch.exists,
                       "Search must not suggest a hidden widget control.")
        XCTAssertFalse(app.staticTexts["Voice, Widgets"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Start voice in"].firstMatch.exists)
        try tap("settings.search.clear")

        let appearance = try revealSettingsButton("settings.general")
        appearance.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
        try waitForControl(app.descendants(matching: .any)["settings.appearance"].firstMatch, named: "appearance")
        XCTAssertFalse(app.descendants(matching: .any)["settings.voiceWidgetDestination"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Applies to Home Screen and Lock Screen widgets."].firstMatch.exists)
        capture("split-appearance-without-widget-settings")
        try leaveSettingsPage()

        let voice = try revealSettingsButton("settings.voice")
        voice.tap()
        let chooseVoice = app.buttons["settings.voice.choose"].firstMatch
        try waitForControl(chooseVoice, named: "settings-voice-choose")
        XCTAssertFalse(app.descendants(matching: .any)["settings.voiceWidgetDestination"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Widgets"].firstMatch.exists)
        chooseVoice.tap()
        try waitForControl(app.buttons["settings.voice.option.marin"].firstMatch, named: "voice-marin")
        try waitForControl(app.buttons["settings.voice.sample.marin"].firstMatch, named: "sample-marin")
        XCTAssertEqual(app.buttons["settings.voice.sample.marin"].firstMatch.label, "Play Marin sample")
        try goBack()
        try leaveSettingsPage()
        try tap("Done")

        let research = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_PROJECT"])
        if !app.buttons["session." + research].firstMatch.exists { try tap("conversation.sidebar") }
        try tap("session." + research)
        try verifyVoiceSetup()
    }
    func testSettingsReview() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_SETTINGS_REVIEW"] == "1", "Requires the isolated Settings review fixture.")
        let section = environment["OC_TEST_SETTINGS_SECTION"] ?? "all"
        let wide = environment["OC_TEST_WIDE"]
        if reviewingSettingsOnPad { XCUIDevice.shared.orientation = .portrait }
        defer { if wide != nil { XCUIDevice.shared.orientation = .portrait } }
        let theme = environment["OC_TEST_SETTINGS_THEME"] == "dark" ? 2 : 1
        let textSize = section == "dictation-large-text"
            ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        try launchAndPair("OC_TEST_PAIR", arguments: ["-unbound.appearance", "<integer>\(theme)</integer>"] + textSize,
                          pasteLink: true)
        if let wide { XCUIDevice.shared.orientation = wide == "2" ? .landscapeRight : .landscapeLeft }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let project = try XCTUnwrap(environment["OC_TEST_PROJECT"])
        if !app.buttons["session." + project].firstMatch.exists { try tap("conversation.sidebar") }
        try tap("session." + project)

        if section == "dictation-large-text" {
            try reviewLargeTextDictation()
        } else {
            if section != "project" { try reviewMainSettings(theme: theme == 2 ? "Dark" : "Light") }
            if section != "main" { try reviewProjectSettings() }
        }
        if reviewingSettingsOnPad && wide != nil {
            XCUIDevice.shared.orientation = .portrait
            try requireSettingsPortrait("after landscape review")
            print("Verified the disposable iPad returned to portrait after the landscape Settings review.")
        }
    }

    func testSettingsFinishSnapshots() async throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_SETTINGS_FINISH_CASE"] != nil, "Requires the isolated Settings capture fixture.")
        let layout = try XCTUnwrap(environment["OC_TEST_SETTINGS_FINISH_CASE"])
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_PAIR", arguments: ["-unbound.appearance", "<integer>1</integer>"],
                          verifyDisplayedAddress: true)
        let project = try XCTUnwrap(environment["OC_TEST_PROJECT"])
        try openSnapshotProject(project)
        let captureURL = try XCTUnwrap(environment["OC_TEST_SETTINGS_CAPTURE"])
        switch layout {
        case "phone":
            try openSnapshotProjectSettings()
            try await saveSettingsSnapshot("phone-project-light", to: captureURL)
            try finishSnapshot("channel.settings.done")

            // Relaunch in Dark with only this run's already authenticated loopback server available.
            let link = try XCTUnwrap(environment["OC_TEST_PAIR"])
            let invite = try XCTUnwrap(URLComponents(string: link))
            let port = try XCTUnwrap(invite.port)
            let origin = "http://127.0.0.1:\(port)"
            app.terminate()
            app.launchArguments = ["-unbound.openCode.selected", origin,
                                   "-unbound.openCode.origins", "(\"\(origin)\")",
                                   "-unbound.appearance", "<integer>2</integer>"]
            app.launch()
            try openSnapshotProject(project)
            try tapVisibleButton("conversation.settings")
            try requireTrailingFinish("settings.done")
            try reviewElement("settings.general", label: "Appearance", value: "Dark")
            try await saveSettingsSnapshot("phone-main-dark", to: captureURL)
            try finishSnapshot("settings.done")
            try openSnapshotProjectSettings()
            try await saveSettingsSnapshot("phone-project-dark", to: captureURL)
            try finishSnapshot("channel.settings.done")
        case "duo":
            XCUIDevice.shared.orientation = .landscapeRight
            let window = app.windows.firstMatch
            let stableSideways = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let bounds = window.frame
                return bounds.width > 0 && bounds.width > bounds.height
            }, object: nil)
            let ready = await XCTWaiter.fulfillment(of: [stableSideways], timeout: 8)
            XCTAssertEqual(ready, .completed, "The active Duo window did not settle sideways.")
            let bounds = window.frame
            let posture: String
            if bounds.width < 700, bounds.height < 500 {
                posture = "folded"
            } else if bounds.width >= 700, bounds.height >= 500 {
                posture = "unfolded"
            } else {
                XCTFail("The active window does not prove a Duo posture: \(bounds).")
                throw Failure.missing
            }
            try tapVisibleButton("conversation.settings")
            let done = try requireTrailingFinish("settings.done", duoLayout: posture)
            try reviewElement("settings.general", label: "Appearance", value: "Light")
            try await saveSettingsSnapshot("duo-main-\(posture)-light", to: captureURL)
            if posture == "folded" {
                done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                XCTAssertTrue(done.waitForNonExistence(timeout: 5), "Done must close folded Settings.")
            }
            print("Verified Duo \(posture) from active window \(bounds).")
        default:
            XCTFail("Unknown exact Settings capture case.")
        }
    }

    private func openPairedProject(_ project: String, title: String) throws {
        let heading = app.buttons["conversation.project"].firstMatch
        try waitForVisibleFrame(heading, named: "paired conversation", timeout: 24)
        if heading.label == title { return }
        let row = app.buttons["session." + project].firstMatch
        let menu = app.buttons["conversation.sidebar"].firstMatch
        if !row.waitForExistence(timeout: 6), menu.isHittable {
            menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        try tap("session." + project, timeout: 12)
        XCTAssertTrue(waitForLabel(title, on: heading, timeout: 12), "The named fixture project must be open.")
    }

    private func openSnapshotProject(_ project: String) throws {
        let row = app.buttons["session." + project].firstMatch
        if !row.exists { try tap("conversation.sidebar") }
        try tap("session." + project)
    }

    private func openSnapshotProjectSettings() throws {
        try tapVisibleButton("conversation.project")
        try requireTrailingFinish("channel.settings.done")
        try reviewElement("channel.settings.coordinator.agent", label: "Agent", value: "Build")
        try reviewElement("channel.settings.coordinator.model", label: "Model", value: "Second")
    }

    private func finishSnapshot(_ id: String) throws {
        let done = try requireTrailingFinish(id)
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
    }

    private func saveSettingsSnapshot(_ name: String, to mailbox: String) async throws {
        let image = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        // Keep completed screenshots even if XCTest aborts before it writes the result bundle.
        var url = try XCTUnwrap(URLComponents(string: mailbox))
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { throw Failure.missing }
        url.path += "/" + name
        var request = URLRequest(url: try XCTUnwrap(url.url))
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.httpBody = image.pngRepresentation
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "Could not retain the completed Settings screenshot.")
    }

    private func settingsReviewEvidence(_ page: String) {
        let name = "settings-review-" + page
        capture(name)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = name + "-ax"
        tree.lifetime = .keepAlways
        add(tree)
    }

    private func reviewElement(_ id: String, label: String? = nil, value: String? = nil) throws {
        // The identifier subscript rejects strings over 128 characters. This review
        // also asserts the full accessibility copy, not just short control IDs.
        let element = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR label == %@ OR title == %@", id, id, id
        )).firstMatch
        let match = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard element.exists else { return false }
            let named = label.map { element.label.localizedStandardContains($0) } ?? true
            let valued = value.map { amount in
                (element.value as? String)?.localizedStandardContains(amount) == true || element.label.localizedStandardContains(amount)
            } ?? true
            return named && valued
        }, object: nil)
        if XCTWaiter.wait(for: [match], timeout: 12) != .completed {
            settingsReviewEvidence("missing-" + id)
            XCTFail("Missing Settings accessibility element \(id) (label: \(label ?? "any"), value: \(value ?? "any")).")
            throw Failure.missing
        }
    }

    private func reviewOpen(_ id: String) throws {
        let row = app.buttons[id].firstMatch
        try revealSettingsControl(row, named: id, maxDrags: 14)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5)).tap()
    }

    private func reviewPlanAccounts(_ page: String) throws {
        for (id, account, amount) in [("claude-1", "Studio", "72% used"), ("claude-2", "Account 2", "34% used")] {
            try reviewElement("usage.plan.claude-agent.\(id).5h", label: "\(account), 5-hour limit", value: amount)
        }
        settingsReviewEvidence(page)
    }

    private func dismissSettingsReloadConfirmation() throws {
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists && cancel.isHittable {
            cancel.tap()
        } else {
            // The native popover omits Cancel and dismisses through its outside region.
            let outside = app.descendants(matching: .any)["PopoverDismissRegion"].firstMatch
            let popover = app.descendants(matching: .popover).firstMatch
            guard outside.exists, popover.exists else {
                XCTFail("No safe way to dismiss the reload confirmation without reloading.")
                throw Failure.missing
            }
            let frame = app.frame
            let protected = popover.frame.insetBy(dx: -10, dy: -10)
            let points = [CGVector(dx: 0.1, dy: 0.2), CGVector(dx: 0.9, dy: 0.2),
                          CGVector(dx: 0.1, dy: 0.8), CGVector(dx: 0.9, dy: 0.8)]
            let point = try XCTUnwrap(points.first {
                let location = CGPoint(x: frame.minX + frame.width * $0.dx, y: frame.minY + frame.height * $0.dy)
                return outside.frame.contains(location) && !protected.contains(location)
            })
            app.coordinate(withNormalizedOffset: point).tap()
        }
        XCTAssertTrue(app.buttons["opencode.reload.confirm"].firstMatch.waitForNonExistence(timeout: 5))
    }

    @discardableResult
    private func requireTrailingFinish(_ id: String, named label: String = "Done", duoLayout: String? = nil) throws -> XCUIElement {
        let button = app.buttons[id].firstMatch
        guard button.waitForExistence(timeout: 8), button.isHittable else {
            capture("missing-trailing-" + id)
            XCTFail("\(label) must be a visible toolbar button, not an overflow action.")
            throw Failure.missing
        }
        let finish = button.frame
        // The app can retain folded bounds even when the active Duo window has opened.
        let window = app.windows.firstMatch.frame
        XCTAssertEqual(button.label, label)
        XCTAssertTrue(window.contains(finish))
        XCTAssertGreaterThan(finish.midX, window.midX, "\(label) belongs on the right.")
        XCTAssertLessThan(finish.midY, window.midY, "\(label) belongs in the top bar.")
        if id == "settings.done" {
            if let layout = duoLayout ?? ProcessInfo.processInfo.environment["OC_TEST_SETTINGS_DUO_LAYOUT"] {
                switch layout {
                case "folded":
                    XCTAssertLessThan(window.width, 700)
                    XCTAssertGreaterThan(window.width, window.height, "Review the folded Duo sideways, with its side status column.")
                case "unfolded":
                    XCTAssertGreaterThanOrEqual(window.width, 700)
                default:
                    XCTFail("Expected a folded or unfolded Duo layout, got \(layout).")
                }
            }
            let bar = app.navigationBars["Settings"].firstMatch
            if bar.exists, !bar.frame.isEmpty {
                XCTAssertTrue(bar.frame.contains(CGPoint(x: finish.midX, y: finish.midY)))
                XCTAssertGreaterThan(finish.midX, bar.frame.midX, "Done belongs on the right of the Settings header.")
            }
        }
        var rightStatusColumn: CGRect?
        for status in app.descendants(matching: .statusBar).allElementsBoundByIndex {
            let column = status.frame
            if !column.isEmpty, column.height > column.width, column.midX > window.midX {
                rightStatusColumn = column
                XCTAssertFalse(column.intersects(finish), "\(label) must not overlap the Duo status column.")
            }
        }
        print("Toolbar placement \(id): window \(window), button \(finish), right status column \(String(describing: rightStatusColumn)).")
        return button
    }

    private func reviewLargeTextDictation() throws {
        try tapVisibleButton("conversation.settings")
        try reviewOpen("settings.dictation")
        try reviewElement("settings.dictation.server.cohere-local/cohere-transcribe-2.0")
        settingsReviewEvidence("dictation-large-text")
        try revealSettingsControl(app.buttons["settings.dictation.try"].firstMatch, named: "settings.dictation.try", maxDrags: 14)
        settingsReviewEvidence("dictation-large-text-bottom")
        try leaveSettingsPage()
        try requireTrailingFinish("settings.done").tap()
    }

    private func reviewMainSettings(theme: String) throws {
        try tapVisibleButton("conversation.settings")
        try requireTrailingFinish("settings.done")
        try reviewElement("settings.models", label: "Models & agents", value: "First")
        try reviewElement("settings.voice", label: "Voice", value: "Marin")
        try reviewElement("settings.general", label: "Appearance", value: theme)
        settingsReviewEvidence("main")
        _ = try revealSettingsButton("settings.security.lost-device")
        try reviewElement("settings.usage", label: "Plans and limits", value: "Studio, 28% left")
        let server = app.buttons["settings.server"].firstMatch
        let serverValue = try XCTUnwrap(server.value as? String)
        let connected = ", Connected"
        XCTAssertTrue(serverValue.hasSuffix(connected))
        XCTAssertFalse(serverValue.dropLast(connected.count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "The Settings list must show the paired server’s name, not only its state.")
        settingsReviewEvidence("main-bottom")

        let pages: [(id: String, page: String, marker: String)] = [
            ("settings.device.general", "general", "settings.ownerName"),
            ("settings.general", "appearance", "settings.appearance"),
            ("settings.notifications", "notifications", "notifications.requires-https"),
            ("settings.models", "models", "models.settings.default"),
            ("settings.voice", "voice", "settings.voice.choose"),
            ("settings.dictation", "dictation", "settings.dictation.server.cohere-local/cohere-transcribe-2.0"),
            ("settings.proactive", "proactive", "Proactive isn’t running on this server yet. It writes the morning brief, checks in when something needs you and suggests next steps."),
            ("settings.global", "instructions", "instructions.edit-all"),
            ("settings.permissions", "permissions", "permissions.add"),
            ("settings.connections", "connections", "connections.add"),
            ("settings.usage", "plans", "usage.plan.claude-agent"),
            ("settings.server", "server", "settings.server.list"),
            ("settings.security.lost-device", "lost-device", "Stop alerts to a device"),
        ]
        for (id, page, marker) in pages {
            try reviewOpen(id)
            try reviewElement(marker)
            if page == "plans" {
                try reviewPlanAccounts(page)
            } else {
                settingsReviewEvidence(page)
            }

            switch page {
            case "dictation":
                try reviewElement("settings.dictation.apple")
                try reviewElement("settings.dictation.openai")
                try reviewElement("settings.dictation.add")
                try reviewElement("settings.dictation.try")
                try reviewElement("Your cloud service receives your recordings and bills you directly.")
                XCTAssertTrue(app.buttons[marker].firstMatch.isSelected, "Existing private dictation should remain selected.")
            case "voice":
                try reviewElement("settings.voice.speed")
                try reviewElement("settings.voice.timing")
                try reviewElement("settings.voice.style")
                try reviewElement("Changes apply to your next call.")
                try tap(marker)
                try reviewElement("Tap a name to choose it for your next call. Play a sample without changing your voice. Samples are AI-generated.")
                for voice in ["Marin", "Cedar", "Alloy", "Ash", "Ballad", "Coral", "Echo", "Sage", "Shimmer", "Verse"] {
                    try reviewElement("settings.voice.option." + voice.lowercased(), label: voice)
                    try reviewElement("settings.voice.sample." + voice.lowercased(), label: "Play \(voice) sample")
                }
                XCTAssertTrue(app.buttons["settings.voice.option.marin"].firstMatch.isSelected)
                settingsReviewEvidence("voice-picker")
                _ = try revealSettingsButton("settings.voice.sample.verse")
                settingsReviewEvidence("voice-picker-bottom")
                try goBack()
                try reviewElement(marker)
            case "instructions":
                try reviewElement("All projects")
            case "models":
                try reviewElement("Default coordinator")
                try tap(marker)
                try reviewElement("models.search")
                settingsReviewEvidence("server-model-picker")
                try goBack()
            case "server":
                try reviewOpen("opencode.reload")
                try reviewElement("opencode.reload.confirm", label: "Reload server settings")
                try reviewElement("Cancels pending questions and approvals in all chats on this server and stops affected work.")
                settingsReviewEvidence("server-reload-confirmation")
                try dismissSettingsReloadConfirmation()
                try reviewOpen("settings.config")
                try reviewElement("native-settings.key.compaction")
                settingsReviewEvidence("server-advanced")
                try reviewOpen("native-settings.all")
                try reviewElement("Everything OpenCode can read from this server’s settings file.")
                settingsReviewEvidence("server-advanced-editor")
                try goBack()
                try goBack()
                try reviewElement(marker)
            default:
                break
            }
            try leaveSettingsPage()
        }

        let search = app.textFields["settings.search"].firstMatch
        try revealSettingsControl(search, named: "settings-search")
        search.tap()
        search.typeText("zzzznoresult\n")
        try reviewElement("settings.empty")
        settingsReviewEvidence("search-empty")
        try tap("settings.search.clear")
        try revealSettingsControl(search, named: "settings-search")
        search.tap()
        search.typeText("text size")
        let codeSize = "settings.hit.Appearance, Code/Code size"
        try reviewElement(codeSize)
        settingsReviewEvidence("search-code-size")
        try reviewOpen(codeSize)
        try waitForVisibleFrame(app.sliders["settings.codeSize"].firstMatch, named: "old text-size search destination")
        settingsReviewEvidence("search-code-size-destination")
        try leaveSettingsPage()
        let finish = try requireTrailingFinish("settings.done")
        finish.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["settings.done"].firstMatch.waitForNonExistence(timeout: 5))
    }

    private func reviewProjectSettings() throws {
        try tapVisibleButton("conversation.project")
        try reviewElement("channel.settings.back", label: "Back")
        try requireTrailingFinish("channel.settings.done")
        let back = app.buttons["channel.settings.back"].firstMatch
        XCTAssertLessThan(back.frame.midX, app.windows.firstMatch.frame.midX, "Back stays on the left.")
        let agent = app.buttons["channel.settings.coordinator.agent"].firstMatch
        let model = app.buttons["channel.settings.coordinator.model"].firstMatch
        let chat = app.buttons["channel.settings.model"].firstMatch
        try reviewElement("channel.settings.coordinator.agent", label: "Agent", value: "Build")
        try reviewElement("channel.settings.coordinator.model", label: "Model", value: "Second")
        try reviewElement("channel.settings.model", label: "Model and agent for this chat", value: "First")
        XCTAssertLessThan(agent.frame.minY, model.frame.minY)
        XCTAssertLessThan(model.frame.minY, chat.frame.minY)
        XCTAssertFalse(app.buttons["channel.settings.model.use-project"].firstMatch.exists,
                       "The main chat’s model updates when the project model changes; it needs no separate action.")
        settingsReviewEvidence("project")

        let choices: [(id: String, page: String, marker: String)] = [
            ("channel.settings.coordinator.agent", "project-agent", "Also updates this project’s main conversation."),
            ("channel.settings.coordinator.model", "project-model", "models.fallback.model"),
            ("channel.settings.model", "chat-choices", "channel.settings.chat.agent"),
            ("channel.settings.model.general", "project-general-picker", "models.fallback.model"),
            ("channel.settings.model.explore", "project-explore-picker", "models.fallback.model"),
            ("channel.settings.instructions", "project-instructions", "instructions.edit"),
            ("channel.settings.goal", "project-goal", "Set a goal and OpenCode keeps working on it here, round after round, until it’s done."),
            ("channel.settings.schedules", "project-schedules", "schedules.new"),
            ("channel.settings.repositories", "project-repositories", "repositories.add"),
            ("channel.settings.models", "project-other-models", "models.settings.context"),
            ("channel.settings.permissions", "project-permissions", "permissions.add"),
        ]
        for (id, page, marker) in choices {
            try reviewOpen(id)
            try reviewElement(marker)
            try reviewElement("channel.settings.done", label: "Done")
            switch page {
            case "project-model":
                try reviewElement("models.fallback.fallback")
                try reviewElement("Sets the model for Research and the Build agent. It also updates this project’s main conversation.")
            case "project-general-picker":
                try reviewElement("Only for General in this project.")
            case "project-explore-picker":
                try reviewElement("Only for Explore in this project.")
            default: break
            }
            settingsReviewEvidence(page)
            if page == "project-model" {
                try reviewOpen("models.fallback.model")
                try reviewElement("models.search")
                try goBack()
            }
            if page == "chat-choices" {
                try reviewOpen("channel.settings.chat.agent")
                try reviewElement("Same as project (Build)", label: "Same as project (Build)")
                settingsReviewEvidence("chat-agent-menu")
                try tap("Same as project (Build)")
                try reviewElement("channel.settings.chat.model", value: "First")
                try reviewOpen("channel.settings.chat.model")
                try reviewElement("models.search")
                settingsReviewEvidence("chat-model-picker")
                try tap("models.done")
            }
            try goBack()
        }

        try reviewOpen("channel.settings.files")
        try reviewElement("files.search")
        let finishFiles = try requireTrailingFinish("files.done")
        settingsReviewEvidence("project-files")
        finishFiles.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.textFields["files.search"].firstMatch.waitForNonExistence(timeout: 5))

        try reviewOpen("channel.settings.advanced")
        try reviewElement("channel.settings.done", label: "Done")
        try reviewElement("channel.settings.search", label: "Search messages")
        try reviewElement("Research · Project options")
        try reviewElement("native-settings.key.snapshots")
        settingsReviewEvidence("project-advanced")
        try reviewOpen("native-settings.all")
        try reviewElement("What you set here applies to this project alone. The rest comes from the server.")
        settingsReviewEvidence("project-advanced-editor")
        try goBack()
        try goBack()

        let notifications = app.buttons["Notifications"].firstMatch
        try waitForControl(notifications, named: "project-notifications-tab")
        notifications.tap()
        try reviewElement("channel.notifications.on", label: "Notify me about this project")
        settingsReviewEvidence("project-notifications")

        let usage = app.buttons["Usage"].firstMatch
        try waitForControl(usage, named: "project-usage-tab")
        usage.tap()
        try reviewElement("channel.settings.limits", label: "Plans and limits", value: "No subscriptions")
        settingsReviewEvidence("project-usage")
        try reviewOpen("channel.settings.usage")
        try reviewElement("channel.settings.done", label: "Done")
        try reviewElement("Chat context")
        settingsReviewEvidence("project-context")
        try goBack()
        try reviewOpen("channel.settings.limits")
        try reviewElement("channel.settings.done", label: "Done")
        try reviewPlanAccounts("project-plans")
        try goBack()

        let general = app.buttons["General"].firstMatch
        try waitForControl(general, named: "project-general-tab")
        general.tap()
        try reviewElement("channel.settings.coordinator.model", value: "Second")
        try reviewElement("channel.settings.model", value: "First")
        settingsReviewEvidence("project-model-unchanged")
        try tap("channel.settings.back")
        XCTAssertTrue(app.buttons["channel.settings.back"].firstMatch.waitForNonExistence(timeout: 8))
        try tapVisibleButton("conversation.project")
        try tap("channel.settings.done")
        XCTAssertTrue(app.buttons["channel.settings.done"].firstMatch.waitForNonExistence(timeout: 8))
    }

    private func saveDriveSnapshot(_ name: String) async throws {
        let image = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let mailbox = ProcessInfo.processInfo.environment["OC_TEST_DRIVE_CAPTURE"],
              let base = URL(string: mailbox) else { return }
        var request = URLRequest(url: base.appendingPathComponent(name))
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.httpBody = image.pngRepresentation
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204, "Could not save the Drive picture.")
    }

    func testDriveInlinePictures() async throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OC_TEST_DRIVE_PAIR"] != nil,
                          "Use the isolated Drive pictures fixture.")
        func reveal(_ label: String) -> XCUIElement {
            let target = app.buttons[label].firstMatch
            for _ in 0..<10 where !(target.exists && target.isHittable) {
                app.swipeUp()
            }
            return target
        }
        func finishPreview() throws {
            let done = app.buttons["Done"].firstMatch
            try waitForControl(done, named: "drive-preview-done", timeout: 10)
            done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(done.waitForNonExistence(timeout: 8))
        }
        func shoot(_ appearance: String) async throws {
            let settings = app.buttons["conversation.settings"].firstMatch
            guard settings.waitForExistence(timeout: 25) else {
                capture("drive-missing-\(appearance)")
                XCTFail("Couldn’t reach the paired conversation.")
                throw Failure.missing
            }
            let photo = reveal("Photo.png")
            XCTAssertTrue(photo.waitForExistence(timeout: 15), "The picture card is missing.")
            try await Task.sleep(for: .seconds(2))
            try await saveDriveSnapshot("drive-card-\(appearance)")
            photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let previewPage = app.descendants(matching: .any)["files.preview"].firstMatch
            let openedPhoto = previewPage.waitForExistence(timeout: 12)
            if !openedPhoto { try await saveDriveSnapshot("drive-missing-picture-\(appearance)") }
            XCTAssertTrue(openedPhoto, "The picture did not open inside Unbound.")
            try await Task.sleep(for: .seconds(1))
            try await saveDriveSnapshot("drive-picture-\(appearance)")
            XCTAssertTrue(app.buttons["files.preview.open-drive"].firstMatch.exists
                          || app.buttons["Open in Drive"].firstMatch.exists, "Open in Drive is missing.")
            try finishPreview()

            let video = reveal("Clip.mp4")
            XCTAssertTrue(video.waitForExistence(timeout: 15), "The video card is missing.")
            video.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let videoPage = app.descendants(matching: .any)["files.preview"].firstMatch
            XCTAssertTrue(videoPage.waitForExistence(timeout: 20), "The video did not open inside Unbound.")
            try await Task.sleep(for: .seconds(2))
            XCTAssertFalse(app.staticTexts["Couldn’t play this video"].firstMatch.exists, "The video did not play.")
            try await saveDriveSnapshot("drive-video-\(appearance)")
            try finishPreview()

            let document = reveal("Plan notes")
            XCTAssertTrue(document.waitForExistence(timeout: 15), "The document card is missing.")
            document.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            let preview = app.descendants(matching: .any)["files.preview"].firstMatch
            XCTAssertTrue(preview.waitForExistence(timeout: 20), "The document did not open as a PDF.")
            try await saveDriveSnapshot("drive-document-open-\(appearance)")
            try await Task.sleep(for: .seconds(2))
            try await saveDriveSnapshot("drive-document-\(appearance)")
            try finishPreview()
        }
        try launchAndPair("OC_TEST_DRIVE_PAIR", arguments: ["-unbound.appearance", "<integer>1</integer>"])
        try await shoot("light")
        app.terminate()
        app.launchArguments = ["-unbound.appearance", "2"]
        app.launch()
        try await shoot("dark")
    }

    func testChatFileLinkPlaysAudio() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OC_TEST_CHAT_AUDIO_PAIR"] != nil,
                          "Use the isolated --chat-audio fixture.")
        try launchAndPair("OC_TEST_CHAT_AUDIO_PAIR")

        // The preview's container identifier wraps these controls, so match the labels people see.
        let toggle = app.buttons.matching(NSPredicate(format: "label IN {'Play', 'Pause'}")).firstMatch
        let position = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Elapsed:'")).firstMatch
        let duration = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Duration:'")).firstMatch
        let progress = app.sliders.matching(NSPredicate(format: "label == 'Playback position'")).firstMatch

        func playFromChat(_ linkName: String, shot: String) throws {
            let link = app.links[linkName].firstMatch
            try waitForControl(link, named: "audio link in the stored reply: " + linkName, timeout: 20)
            link.tap()
            XCTAssertTrue(toggle.waitForExistence(timeout: 12), "The audio preview should open for " + linkName)
            XCTAssertEqual(toggle.label, "Play")
            XCTAssertEqual(position.label, "Elapsed: 0:00")
            XCTAssertEqual(duration.label, "Duration: 0:08")
            capture(shot + "-paused")
            toggle.tap()
            let advancing = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label != 'Elapsed: 0:00'"), object: position)
            XCTAssertEqual(XCTWaiter.wait(for: [advancing], timeout: 5), .completed,
                           "The decoded audio must actually advance for " + linkName)
            XCTAssertEqual(toggle.label, "Pause")
            capture(shot + "-playing")
            toggle.tap()
            XCTAssertEqual(toggle.label, "Play")
            progress.adjust(toNormalizedSliderPosition: 0.75)
            let seeked = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label IN {'Elapsed: 0:05', 'Elapsed: 0:06', 'Elapsed: 0:07'}"),
                object: position)
            XCTAssertEqual(XCTWaiter.wait(for: [seeked], timeout: 4), .completed)
            toggle.tap()
            let later = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label IN {'Elapsed: 0:07', 'Elapsed: 0:08'}"), object: position)
            XCTAssertEqual(XCTWaiter.wait(for: [later], timeout: 4), .completed,
                           "Playback should resume from the seek position.")
            try tapVisibleButton("Done")
            XCTAssertTrue(toggle.waitForNonExistence(timeout: 8), "Closing the preview should stop its player.")
        }

        try playFromChat("Play WAV sample", shot: "audio-wav")
        try playFromChat("Play M4A sample", shot: "audio-m4a")
        let wavLink = app.links["Play WAV sample"].firstMatch
        try waitForControl(wavLink, named: "audio link after closing its preview")
        wavLink.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        XCTAssertEqual(toggle.label, "Play")
        XCTAssertEqual(position.label, "Elapsed: 0:00", "Reopening must start a fresh player.")
        try tapVisibleButton("Done")
        let missing = app.links["Missing sample"].firstMatch
        try waitForControl(missing, named: "link to a missing file")
        missing.tap()
        XCTAssertTrue(app.staticTexts["OpenCode couldn’t find this file in the selected workspace."].firstMatch
            .waitForExistence(timeout: 8))
        capture("audio-missing")
    }

    func testPrivateServerAndConversation() throws {
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_PAIR", screenshot: "01-welcome")
        let menu = app.buttons["conversation.settings"].firstMatch
        if !menu.waitForExistence(timeout:14) {
            capture("pairing-problem")
            XCTFail("Couldn’t reach the paired project.")
        }
        capture("02-project")
        if !app.buttons["sidebar.everything"].firstMatch.exists {
            try tap("conversation.sidebar")
            XCTAssertTrue(app.buttons["sidebar.everything"].firstMatch.waitForExistence(timeout:8))
        }
        capture("10-sidebar")
        if hasWideSidebar {
            let today = app.buttons["tasks.today"].firstMatch
            XCTAssertTrue(today.waitForExistence(timeout: 10), "Wide iPad should open directly into the three-column workspace.")
            try tap("tasks.today")
            let waiting = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_WAITING_CHILD"])
            let decision = app.buttons["tasks.row." + waiting].firstMatch
            let presented = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label CONTAINS[c] %@", "Which day should the review start?"), object: decision)
            XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: 18), .completed)
            try waitForControl(app.buttons["tasks.all"].firstMatch, named: "tasks.all")
            capture("38-all-channels-today")
            try tap("tasks.all")
            capture("39-all-channels")
            try tap("tasks.chat.close")
        }
        let project = app.buttons["session." + (try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_PROJECT"]))].firstMatch
        XCTAssertTrue(project.waitForExistence(timeout:8))
        project.tap()
        let heading = app.buttons["conversation.project"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout:8))
        XCTAssertEqual(heading.label, "Research")
        capture("14-channel-selected")
        try verifyTranscriptTaskReferences()
        try verifyModelPicker()
        try verifyDock()
        try verifyTerminal()
        try verifyVoiceSetup()
        try verifySavedVoiceCaptions()
        try tapVisibleButton("conversation.connections")
        try requireTrailingFinish("native-connections.close", named: "Close")
        XCTAssertTrue(app.buttons["plugins.connected.count"].firstMatch.waitForExistence(timeout:10))
        capture("03-connections")
        try tap("plugins.search")
        let search = app.descendants(matching:.any)["plugins.search"].firstMatch
        search.typeText("superpowers\n")
        try tap("plugins.opencode-extension.superpowers")
        try waitForControl(app.buttons["plugin.install"].firstMatch, named: "plugin-install", timeout: 12)
        capture("04-superpowers")
        try goBack()
        try tap("native-connections.close")
        try verifySettingsHome()
        try openSettingsConnections()
        try tap("plugins.connected.count")
        capture("05-connected")
        try leaveSettingsConnections()
        let searchSettings = app.textFields["settings.search"].firstMatch
        try revealSettingsControl(searchSettings, named: "settings-search")
        searchSettings.tap()
        searchSettings.typeText("configuration file\n")
        try tap("settings.config")
        let settingsModel = app.buttons["native-settings.key.shell"].firstMatch
        if !settingsModel.waitForExistence(timeout: 14) {
            capture("missing-native-configuration")
            XCTFail("The server configuration did not offer its shell field.")
        }
        capture("06-settings")
        try leaveSettingsPage()
        try tap("settings.search.clear")
        try revealSettingsControl(searchSettings, named: "settings-search")
        searchSettings.tap()
        searchSettings.typeText("notifications\n")
        try tap("settings.notifications")
        XCTAssertTrue(app.descendants(matching: .any)["notifications.requires-https"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["notifications.enable"].firstMatch.exists)
        XCTAssertFalse(app.switches["notifications.switch"].firstMatch.exists)
        capture("34-notifications")
        try leaveSettingsPage()
        if app.buttons["Done"].firstMatch.waitForExistence(timeout:5) { app.buttons["Done"].firstMatch.tap() }
        try tap("conversation.composer")
        let input = app.descendants(matching:.any)["conversation.composer"].firstMatch
        input.typeText("Check the project brief.")
        try tap("conversation.send")
        let reply = app.staticTexts.containing(NSPredicate(format:"label CONTAINS %@", "The project brief is ready")).firstMatch
        if !reply.waitForExistence(timeout:25) { capture("send-problem"); XCTFail("Missing answer from OpenCode.") }
        XCTAssertTrue(app.descendants(matching:.any)["conversation.running"].firstMatch.waitForNonExistence(timeout:12))
        reply.press(forDuration:0.9)
        XCTAssertFalse(app.buttons["Delete"].firstMatch.exists)
        try tap("message.copy")
        XCTAssertTrue(reply.exists)
        capture("07-reply")
        reply.press(forDuration: 0.9)
        try tap("message.select-text")
        let selection = app.textViews["message.selection.text"].firstMatch
        XCTAssertTrue(selection.waitForExistence(timeout: 5))
        XCTAssertTrue((selection.value as? String ?? "").contains("The project brief is ready"))
        XCTAssertTrue(app.descendants(matching: .any)["conversation.composer"].firstMatch.isHittable,
                      "Selecting text should stay in the conversation.")
        capture("07b-select-text")
        try tap("message.selection.copy")
        XCTAssertTrue(selection.waitForNonExistence(timeout: 5))
        XCTAssertTrue(reply.waitForExistence(timeout: 5))
        app.launchArguments = []
        app.terminate()
        app.launch()
        XCTAssertTrue(reply.waitForExistence(timeout:20))
        capture("08-reconnected")
        let channelTitle = app.buttons["conversation.project"].firstMatch
        try waitForControl(channelTitle, named: "active-channel-after-relaunch")
        channelTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        // The name opens the settings and leaves the tasks alone.
        let coordinatorAgent = app.buttons["channel.settings.coordinator.agent"].firstMatch
        let coordinatorModel = app.buttons["channel.settings.coordinator.model"].firstMatch
        let chatChoice = app.buttons["channel.settings.model"].firstMatch
        try waitForControl(coordinatorAgent, named: "project-coordinator-agent")
        try waitForControl(coordinatorModel, named: "project-coordinator-model")
        try waitForControl(chatChoice, named: "chat-model-and-agent")
        XCTAssertLessThan(coordinatorAgent.frame.minY, coordinatorModel.frame.minY)
        XCTAssertLessThan(coordinatorModel.frame.minY, chatChoice.frame.minY)
        XCTAssertEqual(chatChoice.label, "Model and agent for this chat")
        XCTAssertTrue(app.buttons["channel.settings.goal"].firstMatch.waitForExistence(timeout:10))
        capture("09-channel")
        XCTAssertFalse(app.buttons["channel.settings.model.use-project"].firstMatch.exists,
                       "A sidebar channel applies a Coordinator change without a second action.")
        chatChoice.tap()
        try waitForControl(app.descendants(matching: .any)["channel.settings.chat.agent"].firstMatch, named: "chat-agent-control")
        try waitForControl(app.buttons["channel.settings.chat.model"].firstMatch, named: "chat-model-control")
        capture("09a-chat-model-and-agent")
        try goBack()
        try revealSettingsButton("channel.settings.repositories").tap()
        try waitForControl(app.buttons["repositories.add"].firstMatch, named: "add-repository-in-repositories")
        capture("09e-project-repositories")
        try goBack()
        try revealSettingsButton("channel.settings.advanced").tap()
        try waitForControl(app.buttons["channel.settings.search"].firstMatch, named: "project-advanced-chat-search")
        XCTAssertTrue(app.buttons["channel.settings.compact"].firstMatch.label.hasPrefix("Summarize now"))
        XCTAssertTrue(app.buttons["native-settings.key.snapshots"].firstMatch.waitForExistence(timeout: 10),
                      "Project options belong on Advanced itself.")
        XCTAssertTrue(app.buttons["native-settings.all"].firstMatch.exists, "The alternate editor stays at the end.")
        capture("09f-project-advanced")
        try goBack()
        try revealSettingsButton("Notifications").tap()
        XCTAssertTrue(app.descendants(matching: .any)["channel.notifications.on"].firstMatch.waitForExistence(timeout:10))
        capture("09b-channel-notifications")
        app.buttons["Usage"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["channel.settings.usage"].firstMatch.waitForExistence(timeout:10))
        capture("09c-channel-usage")
        try tap("Done")
        try tap("conversation.composer")
        input.typeText("Keep the order.")
        // Return alone may send, Shift and Return never does.
        input.typeKey(.return, modifierFlags: .shift)
        app.typeText("Expand the project brief.")
        XCTAssertEqual(input.value as? String, "Keep the order.\nExpand the project brief.")
        try tap("conversation.send")
        let latest = app.buttons["conversation.latest"].firstMatch
        let folded = app.buttons.matching(NSPredicate(format: "label == %@", "Show more"))
        // A quick reply can finish before this looks.
        _ = app.descendants(matching: .any)["conversation.running"].firstMatch.waitForExistence(timeout: 10)
        XCTAssertTrue(app.descendants(matching: .any)["conversation.running"].firstMatch.waitForNonExistence(timeout: 25))
        XCTAssertEqual(folded.count, 0, "A long reply shows in full.")
        let start = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Milestone 01 is ready for review.")).firstMatch
        let showsStart = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard start.exists else { return false }
            // The accessibility element can be much taller than the viewport. Its first line matters.
            let y = start.frame.minY
            let header = self.app.buttons["conversation.project"].firstMatch.frame
            return y >= header.maxY && y < input.frame.minY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [showsStart], timeout: 6), .completed,
                       "Following an oversized new reply should show its beginning without a scroll.")
        let from = app.coordinate(withNormalizedOffset:CGVector(dx:0.65,dy:0.25))
        let to = app.coordinate(withNormalizedOffset:CGVector(dx:0.65,dy:0.55))
        from.press(forDuration:0.05,thenDragTo:to)
        XCTAssertTrue(latest.waitForExistence(timeout:6))
        capture("15-reading-long-reply")
        latest.tap()
        XCTAssertTrue(latest.waitForNonExistence(timeout:6))
        capture("16-end-of-long-reply")
        try openTasks()
        if hasWideSidebar { XCTAssertTrue(app.buttons["tasks.scope"].firstMatch.waitForExistence(timeout: 8)) }
        try closeTasks()
        XCTAssertEqual(folded.count, 0)
        channelTitle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try waitForControl(coordinatorModel, named: "channel-coordinator-model")
        XCTAssertFalse(app.buttons["channel.settings.model.use-project"].firstMatch.exists)
        capture("09d-channel-coordinator")
    }
}

extension DirectOpenCodeTests {
    func testWatchMotionInARealChat() async throws {
        continueAfterFailure = false
        let config = ProcessInfo.processInfo.environment
        try XCTSkipIf(config["OC_TEST_WATCH_CONTROL"] == nil, "Requires the isolated Watch fixture.")
        let control = try XCTUnwrap(config["OC_TEST_WATCH_CONTROL"].flatMap(URL.init))
        let clock = ProcessInfo.processInfo.systemUptime
        func mark(_ label: String) {
            print("WATCH-MOTION \(label) \(ProcessInfo.processInfo.systemUptime - clock)")
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
        }
        func drag(_ from: CGPoint, _ to: CGPoint, velocity: XCUIGestureVelocity) {
            point(from.x, from.y).press(forDuration: 0.05, thenDragTo: point(to.x, to.y),
                                       withVelocity: velocity, thenHoldForDuration: 0)
        }
        try launchAndPair("OC_TEST_WATCH_PAIR")
        let chat = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The field notes are ready to read.")).firstMatch
        if !chat.waitForExistence(timeout: 8) {
            if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
            try tap("session." + (try XCTUnwrap(config["OC_TEST_WATCH_CHAT"])))
        }
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        let (_, result) = try await URLSession.shared.data(from: control.appending(path: "picture"))
        XCTAssertEqual((result as? HTTPURLResponse)?.statusCode, 200)
        let preview = app.descendants(matching: .any)["watch.open"].firstMatch
        let details = app.descendants(matching: .any)["watch.detail"].firstMatch
        let strip = app.descendants(matching: .any)["watch.show"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        capture("motion-00-ready")
        let a = preview.frame
        mark("slow-start")
        drag(CGPoint(x: a.midX, y: a.midY), CGPoint(x: a.midX - 78, y: a.midY + 88), velocity: .slow)
        mark("slow-up")
        capture("motion-01-slow-drag")
        let b = preview.frame
        XCTAssertLessThan(b.midX, a.midX - 35) // Watch can move within its shelf, not into the conversation.
        XCTAssertFalse(details.exists, "A drag starting on the preview button must not open it.")
        mark("throw-start")
        drag(CGPoint(x: b.midX, y: b.midY), CGPoint(x: b.midX + 42, y: b.midY + 44), velocity: .fast)
        mark("throw-up")
        capture("motion-02-after-throw")
        let c = preview.frame
        XCTAssertGreaterThan(c.midX, b.midX + 15)
        mark("tuck-start")
        drag(CGPoint(x: c.minX + 23, y: c.midY), CGPoint(x: app.frame.maxX - 6, y: c.midY), velocity: .fast)
        mark("tuck-up")
        XCTAssertTrue(strip.waitForExistence(timeout: 5))
        capture("motion-03-tucked")
        let s = strip.frame
        mark("drawer-drag-start")
        drag(CGPoint(x: s.midX, y: s.midY), CGPoint(x: s.midX - 76, y: s.midY - 28), velocity: .slow)
        mark("drawer-drag-up")
        XCTAssertTrue(strip.exists)
        XCTAssertFalse(preview.exists, "Dragging the tucked tab must not open the viewer.")
        try tap("watch.show")
        XCTAssertTrue(preview.waitForExistence(timeout: 6))
        capture("motion-04-restored")
        try tap("watch.open")
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        mark("button-still-works")
    }

    func testArtifactControlsStayClearOfTheConversationDock() throws {
        continueAfterFailure = false
        let kind = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_ARTIFACT_EDGE_DEVICE"])
        let beside = kind == "duo" || kind == "tablet"
        // Ordinary iPhones pair in portrait, then rotate to exercise the short artifact layout.
        // In landscape the welcome form can put the link's hit point below the viewport.
        if kind == "duo" || kind == "tablet" {
            XCUIDevice.shared.orientation = kind == "duo" ? .landscapeRight : .landscapeLeft
        } else {
            XCUIDevice.shared.orientation = .portrait
        }
        defer { if kind != "phone" { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_ARTIFACT_EDGE_PAIR", pauseTutorial: true)
        let window = app.windows.firstMatch
        if kind == "landscape" {
            XCUIDevice.shared.orientation = .landscapeLeft
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            }, object: window)
            XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 8), .completed)
        }

        let prefix = "artifacts.detail."
        let chat = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let artifact = app.descendants(matching: .any)["artifacts.detail"].firstMatch
        let divider = app.descendants(matching: .any)["artifact.divider"].firstMatch
        let tasks = app.buttons["dock.tasks"].firstMatch
        let railIDs = ["dock.chat", "dock.tasks", "dock.make", "dock.computer"]
        let actionIDs = (beside ? ["close", "expand", "comment", "share", "options"] :
                         ["close", "comment", "share", "options"]).map { prefix + $0 }

        func openArtifact() throws {
            let reader = app.descendants(matching: .any)["Read the release notes"].firstMatch
            try waitForVisibleFrame(reader, named: "release-notes-link", timeout: 18)
            reader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            try waitForVisibleFrame(app.buttons[prefix + "share"].firstMatch, named: "loaded-artifact")
        }

        func controlFrames(_ ids: [String]) throws -> [CGRect] {
            try ids.map { id in
                let button = app.buttons[id].firstMatch
                try waitForVisibleFrame(button, named: id)
                XCTAssertTrue(button.isEnabled && app.frame.contains(button.frame), "\(id) is clipped or disabled")
                return button.frame
            }
        }

        try openArtifact()
        capture("artifact-edge-\(kind)")
        XCTAssertEqual(divider.exists, beside, "The test must exercise the expected side-by-side or full-window layout.")
        if beside {
            try waitForVisibleFrame(chat, named: "chat-beside-artifact")
        } else {
            XCTAssertFalse(chat.isHittable, "The single-pane artifact should still cover the chat.")
            XCTAssertFalse(app.buttons[prefix + "expand"].firstMatch.exists)
        }
        let actions = try controlFrames(actionIDs)
        for (index, frame) in actions.enumerated() {
            for next in actions.dropFirst(index + 1) {
                let overlap = frame.intersection(next)
                XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1, "Artifact controls overlap.")
            }
        }

        if kind == "tablet" {
            func at(_ point: CGPoint) -> XCUICoordinate {
                let bounds = window.frame
                return window.coordinate(withNormalizedOffset: CGVector(
                    dx: (point.x - bounds.minX) / bounds.width, dy: (point.y - bounds.minY) / bounds.height))
            }

            let expand = app.buttons[prefix + "expand"].firstMatch
            let target = expand.frame
            let overlap = target.intersection(divider.frame)
            print("ARTIFACT_EDGE tablet expand=\(target) divider=\(divider.frame) overlap=\(overlap)")
            XCTAssertFalse(target.intersects(divider.frame), "The resize target must not cover Expand.")
            at(CGPoint(x: target.minX + 5, y: target.midY)).tap()
            XCTAssertTrue(divider.waitForNonExistence(timeout: 5), "Expand must respond at its leading edge.")
            try tapVisibleButton(prefix + "expand")
            try waitForVisibleFrame(divider, named: "resize-grip")
            let grip = divider.frame
            XCTAssertLessThanOrEqual(grip.height, 64, "Only the visible grip should resize, not the full edge of the page.")
            let start = CGPoint(x: grip.midX, y: grip.midY)
            at(start).press(forDuration: 0.1, thenDragTo: at(CGPoint(x: start.x + 48, y: start.y)))
            let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                divider.frame.minX > grip.minX + 30
            }, object: divider)
            XCTAssertEqual(XCTWaiter.wait(for: [resized], timeout: 5), .completed, "The centered grip must still resize.")
        }

        if kind == "duo" {
            let badge = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "5 open tasks"), object: tasks)
            XCTAssertEqual(XCTWaiter.wait(for: [badge], timeout: 10), .completed)
            let rail = try controlFrames(railIDs)
            capture("artifact-edge-duo-five-tasks")
            let dockEdge = try XCTUnwrap(rail.map(\.minX).min())
            for (id, frame) in zip(actionIDs, actions) {
                XCTAssertTrue(rail.allSatisfy { !$0.intersects(frame) }, "\(id) overlaps the conversation dock.")
                XCTAssertLessThan(frame.midX, dockEdge, "\(id) should not share the dock column.")
            }
            let close = try XCTUnwrap(actions.first)
            XCTAssertTrue(actions.allSatisfy { abs($0.midY - close.midY) < 20 }, "The artifact buttons belong in one header row.")

            chat.tap()
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 6))
            XCTAssertTrue(divider.exists, "Typing leaves the artifact beside the chat.")
            _ = try controlFrames(actionIDs)
            capture("artifact-edge-duo-short-with-keyboard")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.29)).tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6))

            try tapVisibleButton("dock.make")
            XCTAssertTrue(app.buttons["artifacts.files"].firstMatch.waitForExistence(timeout: 8))
            try tapVisibleButton("dock.chat")
            try waitForVisibleFrame(chat, named: "returned-to-chat")
            XCTAssertTrue(artifact.exists)

            try tapVisibleButton("dock.computer")
            XCTAssertTrue(app.buttons["computer.manageServers"].firstMatch.waitForExistence(timeout: 8))
            try tapVisibleButton("dock.chat")
            try waitForVisibleFrame(app.buttons[prefix + "close"].firstMatch, named: "returned-to-artifact")

            try tapVisibleButton("dock.tasks")
            XCTAssertTrue(app.buttons["tasks.chat.close"].firstMatch.waitForExistence(timeout: 8))
            XCTAssertTrue(artifact.waitForNonExistence(timeout: 8))
            try tapVisibleButton("tasks.chat.close")
            try openArtifact()
        }

        try tapVisibleButton(prefix + "comment")
        XCTAssertTrue(app.staticTexts["Tap anywhere, or select some words."].firstMatch.waitForExistence(timeout: 5))
        try tapVisibleButton(prefix + "comment")
        XCTAssertTrue(app.staticTexts["Tap anywhere, or select some words."].firstMatch.waitForNonExistence(timeout: 5))
        try tapVisibleButton(prefix + "options")
        let pin = app.buttons[prefix + "pin"].firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        try tapVisibleButton(prefix + "options")
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        XCTAssertEqual(pin.label, "Unpin")
        pin.tap()

        if beside {
            let point = CGPoint(x: chat.frame.midX, y: chat.frame.midY)
            let bounds = window.frame
            let composerPoint = window.coordinate(withNormalizedOffset: CGVector(
                dx: (point.x - bounds.minX) / bounds.width, dy: (point.y - bounds.minY) / bounds.height))
            let panel = app.descendants(matching: .any)["artifact.panel"].firstMatch
            try tapVisibleButton(prefix + "expand")
            XCTAssertTrue(divider.waitForNonExistence(timeout: 8))
            let covered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                panel.exists && panel.frame.contains(point)
            }, object: panel)
            XCTAssertEqual(XCTWaiter.wait(for: [covered], timeout: 8), .completed)
            capture("artifact-edge-\(kind)-expanded")
            composerPoint.tap()
            let keyboard = app.keyboards.firstMatch
            let beganTyping = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                keyboard.exists || chat.exists && chat.hasFocus
            }, object: keyboard)
            XCTAssertEqual(XCTWaiter.wait(for: [beganTyping], timeout: 2), .timedOut,
                           "A tap on the expanded artifact must not focus the chat composer beneath it.")
            try tapVisibleButton(prefix + "expand")
            XCTAssertTrue(divider.waitForExistence(timeout: 8))
            try waitForVisibleFrame(chat, named: "uncovered-chat")
            composerPoint.tap()
            XCTAssertTrue(keyboard.waitForExistence(timeout: 6) || chat.hasFocus,
                          "The same tap must focus the composer after the artifact shrinks.")
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.30)).tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6))
        }

        try tapVisibleButton(prefix + "close")
        XCTAssertTrue(artifact.waitForNonExistence(timeout: 8))
        try openArtifact()
        try tapVisibleButton(prefix + "share")
        XCTAssertTrue(app.descendants(matching: .any)["artifacts.share"].firstMatch.waitForExistence(timeout: 8),
                      "The first tap on Share must show the share panel.")
        let sendCopy = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Send a copy")).firstMatch
        XCTAssertTrue(sendCopy.waitForExistence(timeout: 5),
                      "The first tap on Share must show the panel's contents, not an empty panel.")
        capture("artifact-share-\(kind)")
    }

    /// The conversation pill leaves a pane that covers the chat; beside the chat it opens settings in one tap.
    func testConversationButtonLeavesPaneOrOpensSettings() throws {
        continueAfterFailure = false
        let orientation = ProcessInfo.processInfo.environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_PAIR")
        XCTAssertTrue(app.buttons["conversation.settings"].firstMatch.waitForExistence(timeout: 14))
        if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
        let project = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_PROJECT"])
        try tap("session." + project)
        let heading = app.buttons["conversation.project"].firstMatch
        try waitForControl(heading, named: "project pill", timeout: 12)
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try waitForControl(composer, named: "conversation")
        let wide = hasWideSidebar

        try tapVisibleButton("conversation.connections")
        let close = app.buttons["native-connections.close"].firstMatch
        try waitForVisibleFrame(close, named: "connections pane")
        heading.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        if wide {
            let goal = app.buttons["channel.settings.goal"].firstMatch
            XCTAssertTrue(goal.waitForExistence(timeout: 10), "Beside the visible chat the pill opens its settings.")
            try tap("Done")
            XCTAssertTrue(goal.waitForNonExistence(timeout: 10))
            try waitForVisibleFrame(close, named: "connections pane after settings")
            try tapVisibleButton("native-connections.close")
        } else {
            XCTAssertFalse(app.buttons["channel.settings.goal"].firstMatch.waitForExistence(timeout: 2),
                           "A pane covering the chat must go back to the chat, not open settings.")
        }
        XCTAssertTrue(close.waitForNonExistence(timeout: 8), "The conversation button must leave the pane.")
        try waitForControl(composer, named: "conversation after leaving the pane")
        capture("conversation-button-left-pane")
    }

    /// Test requirement: with an artifact opened from the chat, the conversation button
    /// leaves it at the same place, with the draft typed before still there.
    func testChatButtonLeavesAnArtifactAtTheSamePlaceWithDraft() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let orientation = environment["OC_TEST_WIDE"]
        if let orientation { XCUIDevice.shared.orientation = orientation == "2" ? .landscapeRight : .landscapeLeft }
        defer { if orientation != nil { XCUIDevice.shared.orientation = .portrait } }
        try launchAndPair("OC_TEST_PAIR")
        XCTAssertTrue(app.buttons["conversation.settings"].firstMatch.waitForExistence(timeout: 14))
        if !app.buttons["sidebar.everything"].firstMatch.exists { try tap("conversation.sidebar") }
        let project = try XCTUnwrap(environment["OC_TEST_PROJECT"])
        try tap("session." + project)
        let heading = app.buttons["conversation.project"].firstMatch
        try waitForControl(heading, named: "project pill", timeout: 12)
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try waitForControl(composer, named: "conversation")
        let wide = hasWideSidebar
        let layout = wide ? "wide" : "phone"

        let reply = try XCTUnwrap(environment["OC_TEST_TASK_REFERENCE_REPLY"])
        let incoming = app.staticTexts[reply].firstMatch
        func dragChat(from: CGFloat, to: CGFloat) {
            let dx = composer.frame.midX / app.frame.width
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: from))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: to))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.15)
        }
        func replyIsOnScreen() -> Bool {
            guard incoming.exists else { return false }
            let frame = incoming.frame
            return !frame.isEmpty && app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
                && frame.maxY < composer.frame.minY - 4 && frame.minY > heading.frame.maxY + 4
        }
        // A wide workspace can open the conversation at its first message; bring the newest reply into view.
        for _ in 0..<10 where !replyIsOnScreen() { dragChat(from: 0.68, to: 0.30) }
        try waitForVisibleFrame(incoming, named: "the newest reply", timeout: 20)
        let draft = "Keep this draft while the artifact is open."
        try tap("conversation.composer")
        composer.typeText(draft)
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists {
            incoming.tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6), "Tapping the transcript closes the keyboard.")
            XCTAssertEqual(composer.value as? String, draft)
        }

        let link = app.descendants(matching: .any)["Read the release summary"].firstMatch
        func readableLink() -> Bool {
            link.exists && link.isHittable && link.frame.minY > heading.frame.maxY + 8
                && link.frame.maxY < composer.frame.minY - 8
        }
        for _ in 0..<16 where !readableLink() { dragChat(from: 0.34, to: 0.70) }
        try waitForVisibleFrame(link, named: "artifact link in the chat", timeout: 8)
        XCTAssertTrue(readableLink(), "The artifact link is visible away from the end of the chat.")
        let before = link.frame
        capture("chat-before-artifact-" + layout)

        link.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let loaded = app.buttons["artifacts.detail.share"].firstMatch
        try waitForVisibleFrame(loaded, named: "loaded artifact", timeout: 18)
        capture("artifact-open-" + layout)

        if wide {
            // Beside the chat, the selected sidebar row is the conversation’s button.
            try tap("session." + project)
        } else {
            // A phone shows an artifact full-screen, where no conversation button is on screen;
            // its own Close must preserve the place and draft just the same.
            try tapVisibleButton("artifacts.detail.close")
        }
        XCTAssertTrue(app.buttons["artifacts.detail.close"].firstMatch.waitForNonExistence(timeout: 8),
                      "The conversation button must leave the artifact.")
        try waitForControl(composer, named: "conversation after the artifact")
        XCTAssertEqual(composer.value as? String, draft, "The draft typed before opening the artifact must still be there.")
        try waitForVisibleFrame(link, named: "same line after leaving the artifact", timeout: 8)
        XCTAssertEqual(link.frame.minY, before.minY, accuracy: 2, "The chat must stay at the same line.")
        capture("chat-after-artifact-" + layout)

        if !wide {
            // On a phone something that covers the chat leaves the header conversation button on screen.
            try tapVisibleButton("conversation.connections")
            let pane = app.buttons["native-connections.close"].firstMatch
            try waitForVisibleFrame(pane, named: "connections cover")
            capture("phone-pane-before-button")
            heading.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            XCTAssertTrue(pane.waitForNonExistence(timeout: 8), "The conversation button must leave the pane.")
            try waitForControl(composer, named: "conversation after the pane")
            XCTAssertEqual(composer.value as? String, draft, "The draft must survive the pane.")
            try waitForVisibleFrame(link, named: "same line after leaving the pane", timeout: 8)
            XCTAssertEqual(link.frame.minY, before.minY, accuracy: 2, "The chat must stay at the same line after the pane.")
            capture("phone-chat-after-pane")
        }
    }

    /// Tapping the iPhone status bar scrolls the chat to its start. It must stay there and offer Latest.
    func testStatusBarTapLeavesTheConversationAtTheTop() throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_CHAT_RETURN_PAIR"] != nil, "Use the isolated --chat-return fixture.")
        let log = try XCTUnwrap(fixture["OC_TEST_CHAT_RETURN_LOG"])
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_CHAT_RETURN_PAIR")
        let header = app.buttons["conversation.settings"].firstMatch
        XCTAssertTrue(header.waitForExistence(timeout: 14), "The fixture must pair with the conversation open.")
        if !app.buttons["session." + log].firstMatch.exists { try tap("conversation.sidebar") }
        try tap("session." + log)
        let anyMarker = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker '")).firstMatch
        XCTAssertTrue(anyMarker.waitForExistence(timeout: 15), "The long conversation must open.")
        let newest = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker 18-'")).firstMatch
        try waitForVisibleFrame(newest, named: "newest reply", timeout: 12)
        XCTAssertFalse(app.buttons["conversation.latest"].firstMatch.exists,
                       "A chat at its newest reply has no Latest button.")
        capture("statusbar-before")
        let status = app.statusBars.firstMatch
        if status.exists && !status.frame.isEmpty {
            status.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.015)).tap()
        }
        let first = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Marker 01-'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 12), "The status bar tap did not reach the start of the chat.")
        let window = app.frame, headerFrame = header.frame
        let stayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard first.exists, !first.frame.isEmpty else { return false }
            return first.frame.minY >= headerFrame.maxY - 2 && first.frame.minY < window.midY
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [stayed], timeout: 8), .completed,
                       "The chat snapped back after the status bar tap.")
        XCTAssertTrue(app.buttons["conversation.latest"].firstMatch.waitForExistence(timeout: 8),
                      "A reader moved away from the end needs the Latest button.")
        capture("statusbar-after")
    }

    /// A streaming reply keeps following through opening and closing the keyboard while typing.
    func testStreamingReplyKeepsFollowingWithKeyboard() async throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_CHAT_FOLLOW_PAIR"] != nil, "Use the isolated --chat-return fixture.")
        let control = try XCTUnwrap(fixture["OC_TEST_CHAT_FOLLOW_CONTROL"].flatMap(URL.init))
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_CHAT_FOLLOW_PAIR")
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        let keyboard = app.keyboards.firstMatch
        let latest = app.buttons["conversation.latest"].firstMatch
        let send = app.buttons["conversation.send"].firstMatch
        let header = app.buttons["conversation.settings"].firstMatch
        try waitForControl(header, named: "paired chat")
        func part(_ name: String) -> XCUIElement {
            // VoiceOver can expose the reply's paragraphs as one text element.
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Stream \(name).")).firstMatch
        }
        func release(_ gate: String) async throws {
            var request = URLRequest(url: control.appending(path: gate))
            request.httpMethod = "POST"
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 204)
        }
        func waitInTranscript(_ part: XCUIElement, named name: String) throws {
            let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard part.exists, composer.exists, header.exists else { return false }
                let frame = part.frame
                return !frame.isEmpty && frame.minY >= header.frame.maxY - 2 && frame.maxY <= composer.frame.minY + 2
            }, object: nil)
            guard XCTWaiter.wait(for: [visible], timeout: 10) == .completed else {
                capture("offscreen-" + name)
                let position = part.exists ? String(describing: part.frame) : "not in the accessibility tree"
                XCTFail("\(name) is outside the readable transcript: \(position)")
                throw Failure.missing
            }
        }

        let previous = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Earlier log ends here.")).firstMatch
        try waitInTranscript(previous, named: "end of the seeded transcript")
        try tap("conversation.composer")
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6), "Typing the prompt opens the keyboard.")
        composer.typeText("Read the streaming tide.")
        try tap("conversation.send")
        try waitInTranscript(part("first"), named: "first streamed words")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Sending the prompt puts the keyboard away.")
        try tap("conversation.composer")
        XCTAssertTrue(keyboard.waitForExistence(timeout: 6), "The keyboard reopened during the streaming reply.")
        composer.typeText("I am still reading this reply.")
        try await release("grow")
        try waitInTranscript(part("next"), named: "streamed words with keyboard")
        assertAboveKeyboard(composer, named: "draft while streaming")
        assertAboveKeyboard(send, named: "Send while streaming")
        XCTAssertFalse(latest.exists, "Opening the keyboard and typing stopped following.")
        capture("streaming-keyboard-open")

        part("next").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 6), "Tapping the transcript closes the keyboard.")
        try await release("finish")
        try waitInTranscript(part("last"), named: "last streamed words")
        XCTAssertFalse(latest.exists, "Closing the keyboard stopped following.")
        XCTAssertEqual(composer.value as? String, "I am still reading this reply.")
        capture("streaming-keyboard-closed")
    }

    private func assertAboveKeyboard(_ element: XCUIElement, named name: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let targetApp = app
        let keyboard = targetApp.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 8), "The software keyboard must be up for \(name).",
                      file: file, line: line)
        let ready = NSPredicate { _, _ in
            guard element.exists, keyboard.exists else { return false }
            let frame = element.frame
            let window = targetApp.frame
            return !frame.isEmpty && frame.minY >= 0 && frame.maxY <= keyboard.frame.minY - 2
                && frame.minX >= 0 && frame.maxX <= window.maxX
        }
        let shown = XCTNSPredicateExpectation(predicate: ready, object: nil)
        guard XCTWaiter.wait(for: [shown], timeout: 5) == .completed else {
            capture("behind-keyboard-" + name.replacingOccurrences(of: " ", with: "-"))
            XCTFail("\(name) stayed behind the keyboard: \(element.frame) vs \(keyboard.frame).", file: file, line: line)
            return
        }
    }

    /// Typing in an inline permission, proposal or sent-decision card keeps its field and buttons above the keyboard.
    func testCardFieldsStayAboveKeyboard() throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        let permission = try XCTUnwrap(fixture["OC_TEST_CARD_PERMISSION"])
        let proposal = try XCTUnwrap(fixture["OC_TEST_CARD_PROPOSAL"])
        let decision = try XCTUnwrap(fixture["OC_TEST_CARD_DECISION"])
        let secret = try XCTUnwrap(fixture["OC_TEST_CARD_SECRET"])
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_CARD_PAIR")
        try waitForControl(app.buttons["conversation.settings"].firstMatch, named: "paired chat")
        func openSession(_ id: String) throws {
            if !app.buttons["session." + id].firstMatch.exists { try tap("conversation.sidebar") }
            try tap("session." + id)
        }

        // Permission: the optional note field in the declining form.
        try openSession(permission)
        let decline = app.descendants(matching: .any)["opencode.permission.decline"].firstMatch
        try waitForVisibleFrame(decline, named: "permission decline")
        decline.tap()
        let note = app.descendants(matching: .any)["opencode.permission.note"].firstMatch
        try waitForVisibleFrame(note, named: "permission note")
        note.tap()
        assertAboveKeyboard(note, named: "permission note")
        assertAboveKeyboard(app.descendants(matching: .any)["opencode.permission.reject"].firstMatch,
                                named: "permission reject")

        // Proposal: the instructions field and Start button.
        try openSession(proposal)
        let offer = app.descendants(matching: .any)["conversation.follow-up.task.0"].firstMatch
        try waitForVisibleFrame(offer, named: "proposal offer")
        offer.tap()
        let instructions = app.descendants(matching: .any)["proposal.text"].firstMatch
        try waitForVisibleFrame(instructions, named: "proposal instructions")
        instructions.tap()
        assertAboveKeyboard(instructions, named: "proposal instructions")
        assertAboveKeyboard(app.descendants(matching: .any)["proposal.start"].firstMatch, named: "proposal start")

        // Sent decision: changing an earlier free-text answer.
        try openSession(decision)
        let sent = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'decisions.sent.'")).firstMatch
        if !sent.waitForExistence(timeout: 10) {
            for _ in 0..<4 where !sent.exists { app.swipeUp() }
        }
        try waitForVisibleFrame(sent, named: "sent decision")
        sent.tap()
        let change = app.buttons["decisions.change.q0"].firstMatch
        let changeRow: XCUIElement
        if !change.waitForExistence(timeout: 5) {
            changeRow = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'decisions.change.'")).firstMatch
            try waitForControl(changeRow, named: "change decision")
        } else {
            changeRow = change
            try waitForControl(changeRow, named: "change decision")
        }
        changeRow.tap()
        let own = app.descendants(matching: .any)["opencode.form.own"].firstMatch
        let editField = app.descendants(matching: .any)["opencode.form.text"].firstMatch
        if own.waitForExistence(timeout: 2) {
            try waitForControl(own, named: "own answer")
            own.tap()
            XCTAssertTrue(editField.waitForExistence(timeout: 5), "The custom answer field must appear.")
        } else {
            try waitForControl(editField, named: "change field")
            editField.tap()
        }
        assertAboveKeyboard(editField, named: "change field")
        assertAboveKeyboard(app.descendants(matching: .any)["opencode.form.submit"].firstMatch, named: "change button")

        // Secret: the password field and its Fill in button.
        try openSession(secret)
        let secretCard = app.descendants(matching: .any)["secret.card"].firstMatch
        try waitForVisibleFrame(secretCard, named: "secret card")
        let secretField = app.descendants(matching: .any)["secret.value"].firstMatch
        try waitForControl(secretField, named: "secret field")
        secretField.tap()
        assertAboveKeyboard(secretField, named: "secret field")
        assertAboveKeyboard(app.descendants(matching: .any)["secret.fill"].firstMatch, named: "secret fill")
    }

    /// A real pending shell permission stays visible and answerable after Home or a cold relaunch while history/list reads wait.
    func testApprovesPendingShellPermissionOnReturn() async throws {
        continueAfterFailure = false
        let fixture = ProcessInfo.processInfo.environment
        let pairKey = "OC_TEST_APPROVAL_RETURN_PAIR"
        try XCTSkipUnless(fixture[pairKey] != nil, "Use the isolated approval-return fixture.")
        let link = try XCTUnwrap(fixture[pairKey])
        let origin = try XCTUnwrap(URLComponents(string: link))
        let controller = try XCTUnwrap(URLComponents(string: try XCTUnwrap(fixture["OC_TEST_APPROVAL_RETURN_CONTROL"])))
        let way = try XCTUnwrap(fixture["OC_TEST_APPROVAL_RETURN_WAY"])
        let absence = try XCTUnwrap(Double(fixture["OC_TEST_APPROVAL_RETURN_ABSENCE"] ?? ""))
        guard origin.scheme == "http", origin.host == "127.0.0.1", origin.port != nil,
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.hasPrefix("/auth/connect/"),
              controller.scheme == origin.scheme, controller.host == origin.host, controller.port == origin.port,
              controller.user == nil, controller.password == nil, controller.query == nil, controller.fragment == nil,
              controller.path.hasPrefix("/approval-return/"), controller.path.hasSuffix("/"),
              ["home", "relaunch"].contains(way), absence >= 1.5 else {
            XCTFail("Expected isolated loopback URLs, a way back and a brief absence for the approval return.")
            throw Failure.missing
        }
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        func control(_ action: String) async throws {
            var address = controller
            address.path += action
            var request = URLRequest(url: try XCTUnwrap(address.url))
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            let (body, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 204 else {
                XCTFail("Approval return \(action): \(String(decoding: body, as: UTF8.self))")
                throw Failure.missing
            }
        }
        let window = app
        let card = app.descendants(matching: .any)["opencode.permission"].firstMatch
        let once = app.descendants(matching: .any)["opencode.permission.once"].firstMatch
        func hittable(_ element: XCUIElement) -> Bool {
            guard element.exists, element.isHittable else { return false }
            let frame = element.frame
            return !frame.isEmpty && window.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
        func waitForCard(_ name: String, timeout: TimeInterval) throws {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard card.exists, once.exists, once.isEnabled, hittable(once) else { return false }
                let frame = card.frame
                return !frame.isEmpty && !frame.intersection(window.frame).isEmpty
            }, object: nil)
            guard XCTWaiter.wait(for: [ready], timeout: timeout) == .completed else {
                capture("approval-return-missing-" + name)
                XCTFail("\(name): the pending shell permission card must be visible and hittable.")
                throw Failure.missing
            }
        }

        let baseline = Date()
        try launchAndPair(pairKey)
        try waitForControl(app.buttons["conversation.settings"].firstMatch, named: "paired chat", timeout: 25)
        if way == "relaunch" {
            try waitForCard("baseline", timeout: 25)
            print(String(format: "APPROVAL RETURN baseline: launch+pair->card=%.2fs", Date().timeIntervalSince(baseline)))
        } else {
            try waitForControl(app.descendants(matching: .any)["conversation.composer"].firstMatch,
                               named: "paired composer", timeout: 25)
            XCTAssertFalse(card.waitForExistence(timeout: 2),
                           "The warm Home baseline must not show a permission before one is requested.")
            print(String(format: "APPROVAL RETURN baseline: launch+pair->chat=%.2fs", Date().timeIntervalSince(baseline)))
        }
        capture("approval-return-baseline")

        XCUIDevice.shared.press(.home)
        // Let backgrounding cancel foreground reads before arming the hold, so held requests belong to the return.
        try await Task.sleep(for: .milliseconds(500))
        try await control("hold")
        if way == "home" { try await control("ask") }
        try await Task.sleep(for: .seconds(absence))
        let returned = Date()
        if way == "home" {
            app.activate()
        } else {
            app.terminate()
            app.launchArguments = []
            app.launch()
        }
        try waitForCard("return-" + way, timeout: 25)
        let returnSeconds = Date().timeIntervalSince(returned)
        capture("approval-return-before-answer-" + way)

        // Both unrelated reads must still be waiting at the moment the real card is tapped.
        try await control("check")
        XCTAssertTrue(hittable(once), "The permission card must remain tappable while history and list reads wait.")
        print(String(format: "APPROVAL RETURN way=%@ absence=%.1fs return->card=%.2fs", way, absence, returnSeconds))
        let tapped = Date()
        once.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !card.exists && !once.exists },
                                                object: nil)
        guard await XCTWaiter.fulfillment(of: [cleared], timeout: 12) == .completed else {
            capture("approval-return-not-cleared-" + way)
            XCTFail("Tapping the real permission card did not clear it after the native reply.")
            throw Failure.missing
        }
        print(String(format: "APPROVAL RETURN way=%@ tap->cleared=%.2fs", way, Date().timeIntervalSince(tapped)))
        capture("approval-return-cleared-" + way)
        try await control("release")
    }
}

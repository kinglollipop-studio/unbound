import UIKit
import XCTest

@MainActor
final class DirectMockupApprovalTests: XCTestCase {
    private let app = XCUIApplication()
    private let approveID = "artifacts.review.approve"
    private let changesID = "artifacts.review.changes"
    private let versionsID = "artifacts.review.versions"
    private let closeID = "artifacts.detail.close"

    func testReviewVisitorCommentsAndDeliverNativeQuote() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_VISITOR_PAIR"] != nil, "Use the isolated shared visitor review lane.")
        continueAfterFailure = false
        let device = try XCTUnwrap(fixture["OC_TEST_VISITOR_DEVICE"])
        XCTAssertTrue(["phone", "tablet"].contains(device))
        let tablet = device == "tablet"
        let appearance = try XCTUnwrap(fixture["OC_TEST_VISITOR_APPEARANCE"])
        XCTAssertTrue(["light", "dark"].contains(appearance))
        let artifact = try XCTUnwrap(fixture["OC_TEST_VISITOR_ARTIFACT"])
        let named = try XCTUnwrap(Int(fixture["OC_TEST_VISITOR_NAMED_ROW"] ?? ""))
        let guest = try XCTUnwrap(Int(fixture["OC_TEST_VISITOR_PUBLIC_ROW"] ?? ""))
        XCTAssertTrue(named > 0 && guest > 0 && named != guest)
        let inbox = "artifacts.visitor-comments"
        let note = "Please make a shortlist."
        let quoteTitle = "Visitor comments on A coastal walk"
        let bar = button(inbox)
        let finish = button(inbox + ".close")
        let expand = button("artifacts.detail.expand")

        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try pair(try XCTUnwrap(fixture["OC_TEST_VISITOR_PAIR"]), light: appearance == "light", tablet: tablet)
        if tablet {
            try requirePadKeyboardAway()
            XCUIDevice.shared.orientation = .landscapeLeft
            try wait("landscape visitor review", timeout: 8) { self.app.frame.width > self.app.frame.height }
        } else {
            XCTAssertGreaterThan(app.frame.height, app.frame.width)
        }
        let make = button("sidebar.make")
        try wait("Make in the paired app", timeout: 30) { make.isHittable || self.button("dock.make").isHittable }
        try tap(make.isHittable ? make : button("dock.make"))
        try openFromGallery(artifact)
        try visible(webText("A coastal walk"), named: "the exact source page")
        if tablet && expand.exists && expand.label == "Fill the window" {
            try tap(expand)
            try waitForLabel("Leave the full window", on: expand)
        }
        try visible(bar, named: "visitor comments bar")
        if tablet {
            try wait("the visitor page and count bar to use the landscape window", timeout: 8) {
                let window = self.app.frame
                let web = self.app.webViews.firstMatch
                return web.exists && web.frame.intersection(window).height >= window.height * 0.6
                    && (0...64).contains(window.maxY - bar.frame.maxY)
            }
        }
        try wait("both named pins on the verified source", timeout: 20) {
            let pins = self.app.webViews.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Guest comment "))
            return pins.count == 2
        }
        capture("01-visitor-review-page")
        if !tablet { try tap(bar) }
        try visible(finish, named: "Done in the visitor review header")
        try visible(app.descendants(matching: .any)[inbox + ".status"].firstMatch, named: "Open and Done tabs")
        capture("02-visitor-review-open")

        try tap(button(inbox + ".comment.\(named)"))
        try visible(app.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", " · Email verified")).firstMatch,
                    named: "verified invited visitor")
        capture("03-visitor-review-named")
        try tap(button("Mark as done"))
        try tap(button(inbox + ".comment.\(named)"))
        try visible(button("Reopen"), named: "action for a done comment")
        capture("04-visitor-review-done")
        try tap(button("Reopen"))
        try tap(button(inbox + ".comment.\(guest)"))
        try visible(app.staticTexts["Public link · Name unverified"].firstMatch, named: "unverified public visitor")
        if tablet {
            try wait("the public comment’s source label inside the reader", timeout: 8) {
                let label = self.webText("West Beach")
                let web = self.app.webViews.firstMatch
                return label.exists && web.exists && !label.frame.isEmpty
                    && web.frame.intersection(self.app.frame).contains(label.frame)
            }
        }
        capture("05-visitor-review-public")

        if tablet {
            // In the wide reader, XCTest can find the enabled button but fail
            // its default hit-point check. Use only its visible native frame.
            let more = button(inbox + ".select-more")
            try wait("the enabled Select more action inside the tablet window", timeout: 30) {
                guard more.exists, more.isEnabled, more.label == "Select more" else { return false }
                let frame = more.frame
                return !frame.isEmpty && self.app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
            }
            more.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            try tap(button("Select more"))
        }
        try tap(button("Select all"))
        let field = app.descendants(matching: .any)[inbox + ".note"].firstMatch
        try tap(field, named: "owner note for the selected comments")
        field.typeText(note)
        XCTAssertEqual(field.value as? String, note)
        let keyboard = app.keyboards.firstMatch
        try wait("the software keyboard under the owner note", timeout: 8) {
            keyboard.exists && !keyboard.frame.isEmpty
        }
        try wait("the owner note and Send above the keyboard", timeout: 8) {
            let top = keyboard.frame.minY
            let send = self.button(inbox + ".send")
            let fieldFrame = field.frame, sendFrame = send.frame
            return send.exists && !fieldFrame.isEmpty && !sendFrame.isEmpty
                && fieldFrame.maxY <= top + 1 && sendFrame.maxY <= top + 1
                && self.app.frame.contains(CGPoint(x: fieldFrame.midX, y: fieldFrame.midY))
                && self.app.frame.contains(CGPoint(x: sendFrame.midX, y: sendFrame.midY))
        }
        capture("06-visitor-review-selection")
        try tap(button(inbox + ".send"))
        let draft = app.descendants(matching: .any)["conversation.visitor-feedback.preview"].firstMatch
        try visible(draft, named: "editable visitor quote draft in chat")
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try visible(composer, named: "owner note in the chat composer")
        XCTAssertEqual(composer.value as? String, note)
        capture("07-visitor-review-chat-draft")
        try tap(button("conversation.send"))
        try wait("the sent native quote replacing the draft", timeout: 30) {
            !draft.exists && self.app.staticTexts[quoteTitle].firstMatch.exists
        }
        try visible(app.staticTexts[quoteTitle].firstMatch, named: "sent native quote card")
        capture("08-visitor-review-chat-quote")

        if tablet {
            XCUIDevice.shared.orientation = .portrait
            try wait("portrait restored after visitor review", timeout: 8) {
                self.app.frame.width > 0 && self.app.frame.height > self.app.frame.width
            }
        }
    }

    func testApproveReviseCompareAndApproveNativeMockups() throws {
        let fixture = ProcessInfo.processInfo.environment
        try XCTSkipUnless(fixture["OC_TEST_MOCKUP_PAIR"] != nil, "Run StockOpenCode/run-ui.py --mockup-approvals.")
        continueAfterFailure = false
        let kind = try XCTUnwrap(fixture["OC_TEST_MOCKUP_DEVICE"])
        let appearance = try XCTUnwrap(fixture["OC_TEST_MOCKUP_APPEARANCE"])
        let light = appearance == "light"
        let root = try XCTUnwrap(fixture["OC_TEST_MOCKUP_ROOT"])
        let title = try XCTUnwrap(fixture["OC_TEST_MOCKUP_ROOT_TITLE"])
        let first = try XCTUnwrap(fixture["OC_TEST_MOCKUP_FIRST"])
        let second = try XCTUnwrap(fixture["OC_TEST_MOCKUP_SECOND"])
        let control = try XCTUnwrap(fixture["OC_TEST_MOCKUP_CONTROL"])
        let controlLine = try XCTUnwrap(fixture["OC_TEST_MOCKUP_CONTROL_LINE"])
        let firstLine = try XCTUnwrap(fixture["OC_TEST_MOCKUP_FIRST_LINE"])
        let old = try XCTUnwrap(fixture["OC_TEST_MOCKUP_OLD"])
        let revised = try XCTUnwrap(fixture["OC_TEST_MOCKUP_NEW"])
        let note = try XCTUnwrap(fixture["OC_TEST_MOCKUP_NOTE"])

        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        try pair(try XCTUnwrap(fixture["OC_TEST_MOCKUP_PAIR"]), light: light, tablet: kind == "tablet")
        if kind == "tablet" {
            try requirePadKeyboardAway()
            XCUIDevice.shared.orientation = .landscapeLeft
            try wait("the landscape tablet window", timeout: 8) {
                let size = self.app.frame.size
                return size.height > 0 && size.width > size.height
            }
        } else {
            XCTAssertGreaterThan(app.frame.height, app.frame.width, "Exercise a portrait phone window.")
        }

        let rootRow = button("session." + root)
        let project = button("conversation.project")
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (project.exists && project.label == title) || rootRow.exists || self.button("conversation.sidebar").exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [selected], timeout: 20), .completed)
        if !project.exists || project.label != title {
            if !rootRow.isHittable { try tap(button("conversation.sidebar")) }
            try tap(rootRow)
        }
        try waitForLabel(title, on: project)

        // Enter from the original chat first. The native artifact link can render
        // as a card rather than a text link once OpenCode's asset lookup resolves.
        try openInChat(first, label: "Open Juniper trailhead sign")
        try visible(webText(firstLine), named: firstLine)
        try visible(webText(light ? "Day field notes" : "Dusk field notes"), named: "\(appearance) web appearance")
        try ready(button(approveID))
        try visible(button(changesID), named: "Ask for changes")
        capture("01-first-v1-needs-review")
        try tap(button(approveID))
        try waitForReviewToReturnToChat()
        try waitForLabel(title, on: project)
        try openInChat(first, label: "Open Juniper trailhead sign")
        try visible(webText(firstLine), named: "approved v1 still shows the same page")
        try visible(app.staticTexts["Approved · v1"].firstMatch, named: "first v1 approved")
        capture("02-first-v1-approved")
        try closePreview()

        let sidebarMake = button("sidebar.make")
        try tap(sidebarMake.isHittable ? sidebarMake : button("dock.make"))
        try openFromGallery(control)
        try visible(webText(controlLine), named: controlLine)
        try visible(button("artifacts.detail.comment"), named: "ordinary artifact comments")
        XCTAssertFalse(button(approveID).exists)
        XCTAssertFalse(button(changesID).exists)
        XCTAssertFalse(button(versionsID).exists)
        capture("03-ordinary-artifact")
        try closePreview()

        // The map belongs to a worker in the same project, not the open root.
        // The server fixture checks that decisions appear in the worker only.
        try openFromGallery(second)
        try visible(webText(old), named: old)
        try ready(button(changesID))
        capture("04-map-v1-needs-review")
        try tap(button(changesID))
        try visible(app.staticTexts["Tap a part to add a comment."].firstMatch, named: "pin guidance")
        let target = webText(old)
        try visible(target, named: "HTML paragraph to pin")
        // Use an actual pointer hit in the HTML paragraph, not a mocked
        // bridge event or the whole-page note path.
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let field = app.descendants(matching: .any)["artifacts.comments.text"].firstMatch
        try tap(field, named: "pinned comment editor")
        field.typeText(note)
        XCTAssertEqual(field.value as? String, note)
        capture("05-map-v1-comment-editor")
        try tap(button("artifacts.comments.add"))
        try visible(app.webViews.buttons["Comment 1: " + note].firstMatch, named: "numbered HTML pin")
        capture("06-map-v1-pinned-comment")
        try tap(button("artifacts.comments.send"))

        // Native delivery wakes the original author; the fixture model makes
        // a real native update and requests another review. The app goes to
        // the author; open their actual reply rather than the old Make row.
        try waitForReviewToReturnToChat()
        try openInChat(second, label: "Open Juniper Loop pocket map",
                       question: "Build version 2 of Juniper Loop pocket map as shown?", timeout: 60)
        try visible(webText(revised), named: revised, timeout: 60)
        XCTAssertFalse(webText(old).exists)
        try ready(button(approveID))
        try visible(app.staticTexts["Build version 2 as shown?"].firstMatch, named: "map v2 review")
        capture("07-map-v2-needs-review")

        try visible(app.descendants(matching: .any)[versionsID].firstMatch, named: "version comparison")
        try tap(button("v1"), named: "archived version 1")
        try visible(webText(old), named: "exact archived v1 paragraph")
        XCTAssertFalse(webText(revised).exists)
        XCTAssertFalse(button(approveID).exists, "The archive must not offer an approval for the current version.")
        capture("08-map-compare-v1")
        try tap(button("Back to version 2"))
        try visible(webText(revised), named: "back to exact v2 paragraph")
        try tap(button(approveID))
        try waitForReviewToReturnToChat()
        try openInChat(second, label: "Open Juniper Loop pocket map")
        try visible(webText(revised), named: "retained v2 paragraph")
        try visible(app.staticTexts["Approved · v2"].firstMatch, named: "retained v2 approval")
        capture("09-map-v2-approved")
        if kind == "tablet" {
            XCUIDevice.shared.orientation = .portrait
            try wait("the restored portrait tablet window", timeout: 8) {
                let size = self.app.frame.size
                return size.width > 0 && size.height > size.width
            }
            print("Verified the disposable iPad returned to portrait after the landscape mockup review.")
        }
    }

    private func pair(_ link: String, light: Bool, tablet: Bool) throws {
        let url = try XCTUnwrap(URLComponents(string: link))
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/auth/connect/") else {
            XCTFail("Expected an isolated OpenCode loopback pairing link.")
            throw Failure.missingControl
        }
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture",
                               "-unbound.openCode.origins", "()", "-unbound.appearance", light ? "1" : "2",
                               "-unbound.setupChecklist.profile", "finished"]
        app.launch()
        if tablet {
            try wait("the portrait tablet window before pairing", timeout: 8) {
                let size = self.app.frame.size
                return size.width > 0 && size.height > size.width
            }
            print("Verified the disposable iPad is in portrait before pairing.")
        }
        let field = app.secureTextFields["server.link"].firstMatch
        try ready(field, named: "isolated server link")
        if tablet {
            try DirectFixturePaste.fill(link, in: field, app: app) { try self.requirePadKeyboardAway() }
        } else {
            try DirectFixturePaste.fill(link, in: field, app: app)
        }
        let confirm = button("server.confirm")
        try tap(confirm)
        try waitForLabel("Pair with OpenCode", on: confirm)
        let display = app.staticTexts["server.review-address"].firstMatch
        try wait("the exact loopback endpoint before pairing", timeout: 8) {
            guard display.exists, let reviewed = URLComponents(string: display.label) else { return false }
            return reviewed.scheme == url.scheme && reviewed.host == url.host && reviewed.port == url.port
        }
        print("Verified complete secure pairing input and exact displayed loopback endpoint.")
        try tap(confirm)
    }

    private func requirePadKeyboardAway() throws {
        if UIDevice.current.userInterfaceIdiom == .pad {
            try wait("the iPad keyboard to dismiss before a press or drag", timeout: 5) {
                !self.app.keyboards.firstMatch.exists
            }
        }
    }

    private func button(_ id: String) -> XCUIElement { app.buttons[id].firstMatch }
    private func webText(_ text: String) -> XCUIElement {
        app.webViews.staticTexts.matching(NSPredicate(format: "label ==[c] %@", text)).firstMatch
    }

    private func openFromGallery(_ id: String) throws {
        let strip = app.scrollViews["artifacts.changedToday.items"].firstMatch
        try visible(strip, named: "Changed today artifacts")
        let card = strip.buttons["artifacts.item." + id].firstMatch
        func visibleCenter() -> Bool {
            guard card.exists, !card.frame.isEmpty else { return false }
            let bounds = strip.frame.intersection(app.frame)
            return bounds.contains(CGPoint(x: card.frame.midX, y: card.frame.midY))
        }
        for attempt in 0..<4 where !visibleCenter() {
            try requirePadKeyboardAway()
            if card.exists && !card.frame.isEmpty {
                if card.frame.midX < strip.frame.midX { strip.swipeRight() }
                else { strip.swipeLeft() }
            } else if attempt < 2 {
                strip.swipeLeft()
            } else {
                strip.swipeRight()
            }
        }
        try wait("the identified artifact card in the visible gallery", timeout: 10, until: visibleCenter)
        // The visible card can lack XCTest's default hit point in wide layouts.
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func openInChat(_ id: String, label: String, question: String? = nil, timeout: TimeInterval = 25) throws {
        let links = app.links.matching(identifier: label)
        let cards = app.buttons.matching(identifier: "message.artifact." + id)
        let linkText = app.staticTexts.matching(identifier: label)
        var latest: XCUIElement? {
            if let question {
                // Do not open the map from its older link while the new
                // publication is still in flight.
                guard app.staticTexts[question].firstMatch.exists else { return nil }
                let open = app.buttons.matching(identifier: "Open mockup").allElementsBoundByIndex.filter(\.isHittable)
                if open.count == 1 { return open[0] }
            }
            // The worker has links for both revisions. Prefer the visible,
            // latest link; the artifact ID is the same in either native receipt.
            return links.allElementsBoundByIndex.last(where: { $0.isHittable })
                ?? cards.allElementsBoundByIndex.last(where: { $0.isHittable })
                ?? linkText.allElementsBoundByIndex.last(where: { $0.isHittable })
        }
        let available = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in latest != nil }, object: nil)
        if XCTWaiter.wait(for: [available], timeout: timeout) != .completed {
            // A separate native question can push the last assistant link above the fold.
            let chat = app.scrollViews.firstMatch
            for _ in 0..<3 where latest == nil {
                if chat.exists {
                    try requirePadKeyboardAway()
                    chat.swipeDown()
                }
            }
        }
        let target = try XCTUnwrap(latest, "The native artifact was not reachable from the author's chat.")
        try tap(target, named: label)
    }

    private func closePreview() throws {
        let close = button(closeID)
        try tap(close)
        XCTAssertTrue(close.waitForNonExistence(timeout: 12), "The artifact preview did not close.")
    }

    private func waitForReviewToReturnToChat() throws {
        try wait("review to close and return to its author", timeout: 25) { !self.button(self.closeID).exists }
    }

    private func waitForLabel(_ label: String, on target: XCUIElement) throws {
        try wait(label, timeout: 20) { target.exists && target.label == label }
    }

    private func visible(_ target: XCUIElement, named name: String, timeout: TimeInterval = 20) throws {
        try wait(name, timeout: timeout) {
            guard target.exists else { return false }
            let frame = target.frame
            return !frame.isEmpty && self.app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }
    }

    private func ready(_ target: XCUIElement, named name: String? = nil) throws {
        try wait(name ?? target.identifier, timeout: 30) {
            target.exists && target.isEnabled && target.isHittable
        }
    }

    private func tap(_ target: XCUIElement, named name: String? = nil) throws {
        try ready(target, named: name)
        target.tap()
    }

    private func wait(_ name: String, timeout: TimeInterval, until condition: @escaping () -> Bool) throws {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        guard XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed else {
            capture("failure")
            XCTFail("The isolated mockup fixture could not reach \(name).")
            throw Failure.missingControl
        }
    }

    private func capture(_ name: String) {
        // Keep the full display and its orientation metadata. An app-level
        // screenshot crops the landscape iPad window to a portrait bitmap.
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private enum Failure: Error { case missingControl }
}

/// One native Paste path for the isolated stock fixtures. The shared device
/// launcher owns access to the clipboard; the test only supplies its loopback link.
@MainActor enum DirectFixturePaste {
    static func fill(_ link: String, in field: XCUIElement, app: XCUIApplication,
                     beforePress: (@MainActor () throws -> Void)? = nil) throws {
        let board = UIPasteboard.general
        board.setItems([["public.utf8-plain-text": link]], options: [
            .localOnly: true, .expirationDate: Date().addingTimeInterval(120),
        ])
        let change = board.changeCount
        defer { if board.changeCount == change { board.items = [] } }
        if let beforePress { try beforePress() } else { field.tap() }
        field.press(forDuration: 1)
        let item = app.menuItems["Paste"].firstMatch
        let button = app.buttons["Paste"].firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (item.exists && item.isHittable) || (button.exists && button.isHittable)
        }, object: nil)
        guard XCTWaiter.wait(for: [ready], timeout: 8) == .completed else {
            XCTFail("The secure pairing field did not offer native Paste.")
            throw Failure.paste
        }
        (item.exists && item.isHittable ? item : button).tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for surface in [app, springboard] {
            let allow = surface.alerts.buttons["Allow Paste"].firstMatch
            if allow.exists && allow.isHittable { allow.tap(); break }
        }
        let entered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (field.value as? String)?.count == link.count
        }, object: nil)
        guard XCTWaiter.wait(for: [entered], timeout: 8) == .completed,
              app.buttons["server.confirm"].firstMatch.label == "Continue" else {
            XCTFail("The complete fixture link did not arrive in the secure field.")
            throw Failure.paste
        }
    }

    private enum Failure: Error { case paste }
}

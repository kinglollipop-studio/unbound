import UIKit
import XCTest

@MainActor
final class OCAdaptiveTaskFocusUITests: XCTestCase {
    let app = XCUIApplication()

    enum Failure: Error { case missing }

    private func waitForVisibleFrame(_ target: XCUIElement, named name: String, timeout: TimeInterval = 10) throws {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard target.exists else { return false }
            let frame = target.frame
            return !frame.isEmpty && self.app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
        }, object: target)
        guard XCTWaiter.wait(for: [visible], timeout: timeout) == .completed else {
            XCTFail("Missing visible frame for \(name)")
            throw Failure.missing
        }
    }

    private func tapVisible(_ target: XCUIElement, named name: String, timeout: TimeInterval = 10) throws {
        try waitForVisibleFrame(target, named: name, timeout: timeout)
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func launchAndPair(_ key: String) throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment[key],
                                 "Run the workbench fixture on the 11-inch iPad simulator.")
        let address = try XCTUnwrap(URLComponents(string: link), "Invalid isolated fixture link.")
        guard address.scheme == "http", address.host == "127.0.0.1", address.port != nil,
              address.path.hasPrefix("/auth/connect/") else { throw Failure.missing }
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()",
                               "-unbound.setupChecklist.profile", "finished"]
        app.launch()
        if app.buttons["learn.later"].firstMatch.waitForExistence(timeout: 4) {
            try tapVisible(app.buttons["learn.later"].firstMatch, named: "tutorial dismissal")
        }
        let field = app.secureTextFields["server.link"].firstMatch
        try waitForVisibleFrame(field, named: "server.link", timeout: 15)
        field.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { field.tap() }
        field.typeText(link + "\n")
        let confirm = app.buttons["server.confirm"].firstMatch
        let pairing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pair with OpenCode"),
                                                object: confirm)
        XCTAssertEqual(XCTWaiter.wait(for: [pairing], timeout: 8), .completed)
        try tapVisible(confirm, named: "server.confirm")
    }

    private func openProject(_ id: String, title: String) throws {
        let heading = app.buttons["conversation.project"].firstMatch
        try waitForVisibleFrame(heading, named: "paired conversation", timeout: 24)
        if heading.label == title { return }
        let menu = app.buttons["conversation.sidebar"].firstMatch
        let row = app.buttons["session." + id].firstMatch
        if !row.waitForExistence(timeout: 6), menu.isHittable {
            menu.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        let target = app.buttons["session." + id].firstMatch
        try tapVisible(target, named: "fixture project", timeout: 12)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", title), object: heading)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 12), .completed)
    }

    private func waitForOrientation(landscape: Bool) {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let size = self.app.frame.size
            return size.width > 0 && size.height > 0 && (landscape ? size.width > size.height : size.height > size.width)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 10), .completed)
    }

    private var composerHasKeyboard: Bool {
        let field = app.descendants(matching: .any)["tasks.composer"].firstMatch
        return field.exists && (field.hasFocus || app.keyboards.firstMatch.exists)
    }

    func testTaskComposerKeepsFocusAndDraftAcrossTabletPanelSwitch() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["OC_TEST_RESIZE_PAIR"] != nil, "Use the paired 11-inch iPad fixture.")
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        try launchAndPair("OC_TEST_RESIZE_PAIR")
        try openProject(try XCTUnwrap(environment["OC_TEST_RESIZE_PROJECT"]), title: "Workbench resize fixture")

        let close = app.buttons["tasks.chat.close"].firstMatch
        if !close.exists {
            let dock = app.buttons["dock.tasks"].firstMatch
            try tapVisible(dock, named: "dock tasks", timeout: 10)
        }
        try waitForVisibleFrame(close, named: "tasks heading")
        let panel = app.descendants(matching: .any)["tasks.panel"].firstMatch
        try waitForVisibleFrame(panel, named: "side Tasks panel")
        let field = app.descendants(matching: .any)["tasks.composer"].firstMatch
        try waitForVisibleFrame(field, named: "task composer", timeout: 15)

        let draft = "Keep this task composer focused"
        let center = CGVector(dx: 0.5, dy: 0.5)
        field.coordinate(withNormalizedOffset: center).tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) {
            field.coordinate(withNormalizedOffset: center).tap()
        }
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in self.composerHasKeyboard }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 6), .completed, "The task composer did not take focus.")
        field.typeText(draft)
        XCTAssertEqual(field.value as? String, draft)

        XCUIDevice.shared.orientation = .portrait
        waitForOrientation(landscape: false)
        XCTAssertTrue(panel.waitForNonExistence(timeout: 8), "The iPad must cross into the single-column board.")
        try waitForVisibleFrame(app.descendants(matching: .any)["tasks.workspace"].firstMatch, named: "stacked Tasks workspace")
        try waitForVisibleFrame(field, named: "task composer after turning", timeout: 15)
        XCTAssertEqual(field.value as? String, draft, "Turning the iPad must keep the task draft.")
        XCTAssertTrue(composerHasKeyboard, "Turning the iPad must keep the task composer focused.")
        field.typeText(" again")
        XCTAssertEqual(field.value as? String, draft + " again")

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForOrientation(landscape: true)
        try waitForVisibleFrame(panel, named: "side Tasks panel again")
        try waitForVisibleFrame(field, named: "task composer after turning back", timeout: 15)
        XCTAssertEqual(field.value as? String, draft + " again")
        XCTAssertTrue(composerHasKeyboard, "Turning back must keep the task composer focused.")
    }
}

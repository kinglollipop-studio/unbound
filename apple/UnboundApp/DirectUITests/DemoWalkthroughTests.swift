import XCTest

/// Walks through the built-in demo as a first visitor would: no server, no fixture, no account.
@MainActor
final class DemoWalkthroughTests: XCTestCase {
    private let app = XCUIApplication()
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone && app.frame.width < 600 }

    /// `OC_DEMO_PAUSE` leaves each page up for a while, for a recording.
    private var pause: Double { Double(ProcessInfo.processInfo.environment["OC_DEMO_PAUSE"] ?? "") ?? 0.3 }

    private func look(_ name: String, _ scale: Double = 1) {
        Thread.sleep(forTimeInterval: pause * scale)
        let item = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func tap(_ id: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        press(any(id), id, timeout: timeout, file: file, line: line)
    }

    private func press(_ target: XCUIElement, _ name: String, timeout: TimeInterval = 15,
                       file: StaticString = #filePath, line: UInt = #line) {
        guard target.waitForExistence(timeout: timeout) else {
            look("missing " + name)
            return XCTFail("Missing \(name)", file: file, line: line)
        }
        for _ in 0..<5 where !target.isHittable { app.swipeUp(velocity: .slow) }
        target.tap()
    }

    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }

    private func openDemo(_ arguments: [String] = []) {
        continueAfterFailure = false
        app.launchArguments = ["-unbound.openCode.origins", "()"] + arguments
        app.launch()
        XCTAssertTrue(any("learn.sample").waitForExistence(timeout: 30), "The first screen offers the demo")
        look("01 First screen")
        tap("learn.sample")
        XCTAssertTrue(any("demo.example").waitForExistence(timeout: 20))
        XCTAssertTrue(any("demo.mark").exists, "The demo is marked")
    }

    private func type(_ words: String) {
        let box = any("conversation.composer")
        press(box, "message box")
        box.typeText(words)
        tap("conversation.send")
    }

    private func answerQuestion(_ label: String) {
        press(button(label), label, timeout: 30)
        let send = any("opencode.form.submit")
        if send.waitForExistence(timeout: 1.5), send.isHittable { send.tap() }
    }

    private func waitForReport() {
        XCTAssertTrue(button("Run tests").waitForExistence(timeout: 60), "The work is reported")
    }

    func testTheWholeDemo() {
        openDemo()
        look("02 Empty chat")
        tap("demo.example")
        XCTAssertTrue(button("Browse the shop").waitForExistence(timeout: 30))
        look("03 Question", 2)
        answerQuestion("Browse the shop")
        XCTAssertTrue(any("opencode.permission.once").waitForExistence(timeout: 30))
        look("04 Approval", 2)
        tap("opencode.permission.once")
        XCTAssertTrue(button("3 working").waitForExistence(timeout: 15) || button("2 working").exists, "The tasks work at the same time")
        look("05 Tasks at work")
        waitForReport()
        look("06 Result", 2)

        // The shop preview, its dark mode and a comment.
        tap("message.artifact.art_demo_driftwood_dark")
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 20))
        look("07 Shop preview", 2)
        let dark = page.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'light' OR label CONTAINS[c] 'dark'")).firstMatch
        if dark.waitForExistence(timeout: 5) { dark.tap(); look("08 Shop preview switched", 2) }
        if any("artifacts.comments.add").waitForExistence(timeout: 3) {
            tap("artifacts.comments.add")
            look("09 Comment")
        }
    }

    func testEveryWayOut() {
        openDemo()
        tap("demo.exit")
        XCTAssertTrue(any("learn.scan").waitForExistence(timeout: 10) || any("learn.link").waitForExistence(timeout: 5),
                      "Leaving the demo goes on to connecting")
        look("20 Connect")
        XCTAssertFalse(any("demo.mark").exists)
    }

    func testAnswersWithoutTheExample() {
        openDemo()
        type("What can you do?")
        press(button("Send example"), "Send example", timeout: 30)
        XCTAssertTrue(button("View saved items").waitForExistence(timeout: 30))
        answerQuestion("View saved items")
        XCTAssertTrue(any("opencode.permission.decline").waitForExistence(timeout: 30))
        tap("opencode.permission.decline")
        look("29 Saying no")
        tap("opencode.permission.reject")
        waitForReport()
        look("30 Tests left out")
        press(button("View code"), "View code")
        look("31 Code change", 2)
    }
}
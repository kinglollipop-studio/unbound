import XCTest

/// Walks through the built-in demo as a first visitor would: no server, no fixture, no account.
@MainActor
final class DemoWalkthroughTests: XCTestCase {
    private let app = XCUIApplication()
    private var phone: Bool { UIDevice.current.userInterfaceIdiom == .phone && app.windows.firstMatch.frame.width < 600 }
    /// The unfolded Duo is wide like an iPad but keeps the iPhone's tabs.
    private var docked: Bool { any("dock.chat").exists }
    private var window: XCUIElement { app.windows.firstMatch }

    /// `OC_DEMO_PAUSE` leaves each page up for a while, for a recording.
    private var pause: Double { Double(ProcessInfo.processInfo.environment["OC_DEMO_PAUSE"] ?? "") ?? 0.3 }

    override func setUp() async throws { continueAfterFailure = false }

    /// The unfolded Duo shows the app on its inner display, which isn't the main screen.
    private var unfolded: Bool { ProcessInfo.processInfo.environment["OC_TEST_DUO_UNFOLDED"] == "1" }

    private func look(_ name: String, _ scale: Double = 1) {
        Thread.sleep(forTimeInterval: pause * scale)
        let item = XCTAttachment(screenshot: unfolded ? XCUIScreen.screens.last!.screenshot() : XCUIScreen.main.screenshot())
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }

    private func any(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func tap(_ id: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        guard any(id).waitForExistence(timeout: timeout) else {
            look("missing " + id)
            return XCTFail("Missing \(id)", file: file, line: line)
        }
        // A name can also be on the group around the control, so take the part that can be tapped.
        press(hit(id) ?? any(id), id, timeout: timeout, file: file, line: line)
    }

    private func press(_ target: XCUIElement, _ name: String, timeout: TimeInterval = 15,
                       file: StaticString = #filePath, line: UInt = #line) {
        guard target.waitForExistence(timeout: timeout) else {
            look("missing " + name)
            return XCTFail("Missing \(name)", file: file, line: line)
        }
        for _ in 0..<5 where !target.isHittable { app.swipeUp(velocity: .slow) }
        // A tap on something covered would land on whatever covers it.
        guard target.isHittable else {
            look("covered " + name)
            return XCTFail("Covered \(name)", file: file, line: line)
        }
        target.tap()
    }

    private func button(_ label: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", label)).firstMatch
    }

    private func openDemo(_ arguments: [String] = []) {
        app.launchArguments = ["-unbound.openCode.origins", "()"] + arguments
        print("Reduce Motion is \(UIAccessibility.isReduceMotionEnabled ? "on" : "off")")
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
        // The message box moves up with the keyboard, so wait until both are still.
        Thread.sleep(forTimeInterval: 1)
        box.typeText(words)
        Thread.sleep(forTimeInterval: 1)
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
        look("07 Shop preview", 3)
        let dark = page.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'light' OR label CONTAINS[c] 'dark'")).firstMatch
        if dark.waitForExistence(timeout: 5) { dark.tap(); look("08 Shop preview switched", 2) }
        touch(any("artifacts.detail.comment"), "artifacts.detail.comment")
        look("09 Choose what to comment on")
        press(page.staticTexts["Harbor mug"].firstMatch, "Harbor mug")
        let note = any("artifacts.comments.text")
        touch(note, "comment box")
        Thread.sleep(forTimeInterval: 1)
        note.typeText("Show the sage mug too")
        look("10 Comment")
        touch(any("artifacts.comments.add"), "artifacts.comments.add")
        look("11 Comment added")
        touch(any("artifacts.comments.send"), "artifacts.comments.send")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Your comment is on the shop preview'"))
            .firstMatch.waitForExistence(timeout: 20), "The comment gets an answer in the chat")
        look("12 Comment answered", 2)

        // The code, the tests again, a task and the way out.
        press(button("View code"), "View code")
        XCTAssertTrue(app.staticTexts["Checkout.tsx"].firstMatch.waitForExistence(timeout: 20))
        look("13 Code change", 2)
        finish()
        press(button("Run tests again"), "Run tests again")
        XCTAssertTrue(any("opencode.permission.once").waitForExistence(timeout: 30), "Allowed once asks again")
        look("14 Asked again", 2)
        tap("opencode.permission.once")
        waitForReport()
        look("15 Tests ran again", 2)
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tasks.row.'")).firstMatch
        // Beside the chat, the page took the place of the tasks.
        if docked || !row.exists { touch(any("dock.tasks"), "dock.tasks") }
        look("16 Tasks", 2)
        touch(row, "task row")
        look("17 Task", 2)
        touch(any("tasks.progress.back"), "tasks.progress.back")
        if docked { tap("dock.chat") }
        tap("conversation.settings")
        look("18 Settings", 2)
        finish()
        tap("demo.exit")
        XCTAssertTrue(any("learn.scan").waitForExistence(timeout: 10) || any("learn.link").waitForExistence(timeout: 5),
                      "Leaving the demo goes on to connecting")
        look("19 Connect your computer", 2)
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
        XCTAssertTrue(app.staticTexts["Checkout.tsx"].firstMatch.waitForExistence(timeout: 20))
        look("31 Code change", 2)
    }

    /// The code, the tests and the task pages.
    func testTasksAndCode() {
        openDemo()
        continueAfterFailure = true
        tap("demo.example")
        answerQuestion("Browse the shop")
        tap("opencode.permission.always", timeout: 30)
        if button("3 working").waitForExistence(timeout: 10) {
            button("3 working").tap()
            look("40 Working list", 2)
            window.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.8)).tap()
        }
        waitForReport()
        press(button("View code"), "View code")
        XCTAssertTrue(app.staticTexts["Checkout.tsx"].firstMatch.waitForExistence(timeout: 20))
        look("41 Code", 2)
        finish()
        press(button("Run tests"), "Run tests")
        look("42 Running again", 6)
        if docked { tap("dock.tasks") }
        look("43 Tasks", 2)
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tasks.row.'")).firstMatch
        touch(row, "task row")
        look("44 Task", 3)
        touch(any("tasks.progress.back"), "tasks.progress.back")
    }

    /// Every place around the chat.
    func testPlacesAroundTheChat() {
        openDemo()
        continueAfterFailure = true
        if docked {
            tap("dock.make"); look("50 Artifacts", 2)
            tap("dock.computer"); look("51 Computer", 2)
            tap("dock.chat")
        } else {
            for name in ["Artifacts", "Computer"] { touch(button(name), name); look("50 " + name, 2) }
            app.terminate()
            openDemo()
        }
        tap("conversation.add"); look("52 Add", 2)
        window.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.3)).tap()
        tap("conversation.project"); look("53 Project", 2)
        for id in ["demo.project.changes", "demo.project.permissions"] where any(id).waitForExistence(timeout: 2) {
            tap(id); look("54 " + (id as NSString).pathExtension, 2); back()
        }
        finish()
        if phone {
            tap("conversation.sidebar"); look("55 Sidebar", 2)
            for id in ["sidebar.new", "sidebar.search"] where any(id).exists { tap(id); look("56 " + (id as NSString).pathExtension, 2) }
        } else {
            for name in ["All projects", "New project"] { touch(button(name), name); look("56 " + name, 2); finish() }
            touch(button("Archived"), "Archived")
            look("56 Archived", 2)
        }
    }

    func testConnections() {
        openDemo()
        tap("conversation.connections"); look("57 Connections", 2)
        finish()
        tap("demo.exit")
    }

    func testSettings() {
        openDemo()
        continueAfterFailure = true
        tap("conversation.settings")
        look("60 Settings", 2)
        if docked { app.swipeUp(); look("61 Settings below"); app.swipeDown(); app.swipeDown() }
        for title in ["General", "Appearance", "Permissions", "Notifications", "Models & agents", "Voice", "Proactive", "Connections", "Server", "Advanced", "Help"] {
            var row = hittable(title)
            for _ in 0..<5 where row == nil { app.swipeUp(velocity: .slow); row = hittable(title) }
            guard let row else { look("no row " + title); for _ in 0..<3 { app.swipeDown() }; continue }
            row.tap()
            look("62 " + title, 1.5)
            if docked { back(); Thread.sleep(forTimeInterval: 0.7) }
        }
        // On iPad the list beside the page scrolls by itself.
        let list = window.coordinate(withNormalizedOffset: .init(dx: phone ? 0.5 : 0.12, dy: 0.7))
        for _ in 0..<6 where hit("settings.demo.again") == nil {
            list.press(forDuration: 0.05, thenDragTo: list.withOffset(.init(dx: 0, dy: -260)))
        }
        tap("settings.demo.again")
        XCTAssertTrue(any("demo.example").waitForExistence(timeout: 20), "Start over empties the demo")
        look("70 Started over")
    }

    /// Uses the controls that would need a server. Each has to answer in some way.
    func testWhatNeedsAServer() {
        openDemo()
        continueAfterFailure = true
        for name in ["Photos", "Files", "Commands", "Catch me up", "Project files", "Terminal"] {
            tap("conversation.add")
            Thread.sleep(forTimeInterval: 0.6)
            press(button(name), name)
            look("80 Add " + name, 3)
            app.terminate()
            openDemo()
        }
        if docked { tap("dock.make") } else { touch(button("Artifacts"), "Artifacts") }
        let idea = any("artifacts.create.prompt")
        touch(idea, "artifact idea")
        Thread.sleep(forTimeInterval: 1)
        app.typeText("A size guide")
        touch(any("artifacts.create.send"), "artifact send")
        look("81 Make an artifact", 3)
        app.terminate()
        openDemo()
        if docked { tap("dock.make") } else { touch(button("Artifacts"), "Artifacts") }
        touch(button("Browse project files"), "project files")
        look("82 Browse project files", 3)
        app.terminate()
        openDemo()
        tap("conversation.settings")
        press(hittable("Permissions") ?? button("Permissions"), "Permissions")
        tap("permissions.add")
        look("83 Add a rule", 2)
        touch(app.navigationBars.buttons["Add"].firstMatch, "Add")
        look("84 Rule added", 2)
    }

    /// The page reader's menus, and a reply to a task.
    func testReaderAndTaskReply() {
        openDemo()
        continueAfterFailure = true
        tap("demo.example")
        answerQuestion("Browse the shop")
        tap("opencode.permission.once", timeout: 30)
        waitForReport()
        if docked { tap("dock.tasks") }
        touch(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tasks.row.'")).firstMatch, "task row")
        look("85 Task", 2)
        let reply = any("tasks.progress.replyField")
        touch(reply, "task reply")
        Thread.sleep(forTimeInterval: 1)
        app.typeText("Thanks")
        look("86 Reply typed")
        tap("conversation.send")
        look("87 Reply sent", 3)
        app.terminate()

        openDemo()
        tap("demo.example")
        answerQuestion("Browse the shop")
        tap("opencode.permission.once", timeout: 30)
        waitForReport()
        if docked { tap("dock.tasks") }
        touch(any("tasks.composer"), "tasks.composer")
        Thread.sleep(forTimeInterval: 1)
        app.typeText("Add a gift card")
        touch(any("tasks.submit"), "tasks.submit")
        look("88 Adding a task", 3)
        app.terminate()

        openDemo()
        tap("demo.example")
        answerQuestion("Browse the shop")
        tap("opencode.permission.once", timeout: 30)
        waitForReport()
        tap("message.artifact.art_demo_driftwood_dark")
        _ = app.webViews.firstMatch.waitForExistence(timeout: 20)
        touch(any("artifacts.detail.share"), "share")
        look("89 Share", 3)
        app.terminate()

        openDemo()
        tap("demo.example")
        answerQuestion("Browse the shop")
        tap("opencode.permission.once", timeout: 30)
        waitForReport()
        tap("message.artifact.art_demo_driftwood_dark")
        _ = app.webViews.firstMatch.waitForExistence(timeout: 20)
        touch(any("artifacts.detail.options"), "options")
        press(app.buttons["Pin"].firstMatch, "Pin")
        look("90 Pin", 2)
        touch(any("artifacts.detail.options"), "options")
        press(button("Delete"), "Delete")
        look("91 Delete", 2)
        if let yes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).allElementsBoundByIndex.last(where: { $0.isHittable }) { yes.tap() }
        look("92 Deleted", 3)
    }

    /// What VoiceOver would meet on each step: every part has words, and nothing is too small to reach.
    func testSpokenWords() throws {
        var found: [String] = []
        func audit(_ step: String) throws {
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .trait]) { issue in
                found.append("\(step): \(issue.compactDescription) · \(issue.element?.debugDescription.prefix(160) ?? "no element")")
                return true
            }
            let spoken = app.buttons.allElementsBoundByIndex.filter { $0.exists && $0.label.isEmpty }.map { "unnamed button \($0.identifier) \($0.frame)" }
            found += spoken.map { step + ": " + $0 }
        }
        app.launchArguments = ["-unbound.openCode.origins", "()"]
        app.launch()
        XCTAssertTrue(any("learn.sample").waitForExistence(timeout: 30))
        try audit("first screen")
        tap("learn.sample")
        XCTAssertTrue(any("demo.example").waitForExistence(timeout: 20))
        try audit("empty chat")
        tap("demo.example")
        XCTAssertTrue(button("Browse the shop").waitForExistence(timeout: 30))
        try audit("question")
        answerQuestion("Browse the shop")
        XCTAssertTrue(any("opencode.permission.once").waitForExistence(timeout: 30))
        try audit("approval")
        tap("opencode.permission.once")
        waitForReport()
        try audit("result")
        tap("message.artifact.art_demo_driftwood_dark")
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1)
        try audit("page")
        touch(any("artifacts.detail.close"), "artifacts.detail.close")
        press(button("View code"), "View code")
        XCTAssertTrue(app.staticTexts["Checkout.tsx"].firstMatch.waitForExistence(timeout: 20))
        try audit("code")
        finish()
        if docked { tap("dock.tasks"); try audit("tasks"); tap("dock.chat") }
        tap("conversation.settings")
        XCTAssertTrue(any("settings.demo.again").waitForExistence(timeout: 20) || app.staticTexts["General"].exists)
        try audit("settings")
        let note = XCTAttachment(string: found.isEmpty ? "Nothing found" : found.joined(separator: "\n"))
        note.name = "Spoken words"
        note.lifetime = .keepAlways
        add(note)
        print("AUDIT " + found.joined(separator: "\nAUDIT "))
    }

    /// For a control that is on screen but that the test runner can't name as tappable.
    private func touch(_ target: XCUIElement, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        guard target.waitForExistence(timeout: 15) else {
            look("missing " + name)
            return XCTFail("Missing \(name)", file: file, line: line)
        }
        target.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap()
    }

    private func hittable(_ title: String) -> XCUIElement? {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND NOT identifier BEGINSWITH 'conversation.'", title))
            .allElementsBoundByIndex.first { $0.isHittable }
    }

    private func hit(_ id: String) -> XCUIElement? {
        app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex.first { $0.isHittable }
    }

    private func back() {
        let bar = app.navigationBars.buttons.allElementsBoundByIndex.first { $0.isHittable && $0.frame.minX < 60 }
        if let bar { return bar.tap() }
        for name in ["Back", "Close", "Settings"] {
            let way = app.buttons.matching(NSPredicate(format: "label ==[c] %@", name)).allElementsBoundByIndex
                .first { $0.isHittable && $0.frame.minX < 60 }
            if let way { return way.tap() }
        }
        look("no way back")
    }

    private func finish() {
        for label in ["Done", "Close"] {
            let close = app.buttons[label].firstMatch
            if close.exists, close.isHittable { return close.tap() }
        }
        look("no way to close")
        app.swipeDown(velocity: .fast)
    }
}

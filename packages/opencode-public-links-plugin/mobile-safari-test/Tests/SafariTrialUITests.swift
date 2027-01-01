import XCTest

final class SafariTrialUITests: XCTestCase {
    private let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
    private enum Failure: Error { case missing(String) }

    override func setUp() {
        continueAfterFailure = false
    }

    private func log(_ message: String) {
        print("SAFARI_TRIAL \(ISO8601DateFormatter().string(from: Date())) \(message)")
    }

    private func screenshot(_ name: String) {
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = name
        screen.lifetime = .keepAlways
        add(screen)
    }

    private func failed(_ stage: String) -> Failure {
        log("FAILED \(stage)")
        print(safari.debugDescription)
        screenshot(stage)
        return .missing(stage)
    }

    private func find(_ label: String, type: XCUIElement.ElementType = .any) -> XCUIElement {
        safari.descendants(matching: type).matching(NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", label, label)).firstMatch
    }

    private func require(_ element: XCUIElement, _ stage: String, timeout: TimeInterval = 8) throws {
        guard element.waitForExistence(timeout: timeout) else { throw failed(stage) }
    }

    private func tap(_ element: XCUIElement, _ stage: String, timeout: TimeInterval = 5) throws {
        try require(element, stage, timeout: timeout)
        let rect = element.frame
        let appRect = safari.frame
        let visible = rect.intersection(appRect)
        guard !visible.isNull, !visible.isEmpty, appRect.width > 0 else { throw failed(stage + ": outside screen") }
        log("\(stage) tap \(Int(visible.midX)),\(Int(visible.midY)) enabled=\(element.isEnabled)")
        safari.coordinate(withNormalizedOffset: CGVector(
            dx: (visible.midX - appRect.minX) / appRect.width,
            dy: (visible.midY - appRect.minY) / appRect.height
        )).tap()
    }

    private func webButton(_ title: String) -> XCUIElement {
        safari.webViews.buttons.matching(NSPredicate(format: "label ==[c] %@", title)).firstMatch
    }

    private func phase(_ title: String, _ block: () throws -> Void) rethrows {
        try XCTContext.runActivity(named: title) { _ in try block() }
    }

    private func waitForPage() throws {
        try require(webButton("Add comment"), "Add comment never became available", timeout: 18)
    }

    private func browserButton(_ labels: [String]) -> XCUIElement {
        let predicates = labels.map { NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", $0, $0) }
        return safari.buttons.matching(NSCompoundPredicate(orPredicateWithSubpredicates: predicates)).firstMatch
    }

    private var privateDocument: XCUIElement {
        safari.otherElements.matching(NSPredicate(format: "identifier CONTAINS %@", "IsPrivate=true")).firstMatch
    }

    func testPreparePrivateBrowsing() throws {
        safari.activate()
        if !privateDocument.exists {
            let sidebar = browserButton(["Show Sidebar", "Sidebar"])
            if sidebar.exists {
                try tap(sidebar, "Open Safari sidebar")
            }
            let privateGroup = safari.descendants(matching: .any).matching(NSPredicate(
                format: "label ==[c] %@ OR label ==[c] %@", "Private", "Private, Tab Group"
            )).firstMatch
            if !privateGroup.waitForExistence(timeout: 3) {
                let tabs = browserButton(["TabOverviewButton", "Tabs", "Tab Overview", "Show All Tabs"])
                try tap(tabs, "Open Safari tab overview")
            }
            try tap(privateGroup, "Enter Safari Private Browsing")
            let overview = find("TabOverview")
            if overview.exists {
                let newTab = browserButton(["NewTabButton", "New Tab", "Add Tab", "New Private Tab"])
                try require(newTab, "Private tab overview has no New Tab button")
                newTab.tap()
                if !privateDocument.waitForExistence(timeout: 3) {
                    let done = browserButton(["DoneButton", "Done"])
                    if done.exists { done.tap() }
                }
            }
        }
        try require(privateDocument, "Safari did not enter a real private tab")
    }

    private func reload() throws {
        try tap(browserButton(["ReloadButton", "Reload Page", "refresh"]), "Reload Safari page")
        try waitForPage()
    }

    private func openReceipt(_ marker: String) throws {
        try tap(webButton("Your comments"), "Open Your comments")
        let row = safari.webViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        try tap(row, "Open browser-local receipt")
        try require(webButton("Edit"), "Edit unavailable on receipt")
    }

    private func tapSubmit(_ button: XCUIElement, _ stage: String) throws {
        let keys = safari.keyboards.firstMatch
        // The AX frame can still describe the pre-keyboard dock while the
        // keyboard and Safari chrome are moving the visual viewport.
        if keys.waitForExistence(timeout: 3) {
            let aboveKeyboard = XCTNSPredicateExpectation(predicate: NSPredicate { _,_ in
                button.exists && button.isEnabled && button.isHittable &&
                    !button.frame.isEmpty && button.frame.maxY < keys.frame.minY
            },object:nil)
            guard XCTWaiter.wait(for:[aboveKeyboard],timeout:6) == .completed else {
                throw failed("\(stage): not visible above the keyboard")
            }
        }
        try tap(button, stage)
    }

    private func startPinnedDraft(_ marker: String) throws {
        try waitForPage()
        try tap(webButton("Add comment"), "Add comment")
        try require(find("Tap a spot to place your comment"), "Placement-ready instruction absent")
        let whole = webButton("Comment on the whole page")
        try require(whole, "Missing placement toolbar")
        let screen = safari.frame
        func spot(_ x: Double, _ y: Double) -> XCUICoordinate {
            safari.coordinate(withNormalizedOffset: .init(dx:x, dy: (y-screen.minY)/screen.height))
        }
        let top = whole.frame.maxY
        spot(0.43,top+60).tap()
        let post = webButton("Post comment")
        try require(post,"The first ready coordinate tap didn't open the composer")
        let pin = webButton("Open comment 1")
        try require(pin,"The composer opened without an anchored pin")
        let before = pin.frame
        spot(0.22,min(top+220,screen.maxY-200)).tap()
        let moved = XCTNSPredicateExpectation(
            predicate:NSPredicate { _,_ in
                guard pin.exists else { return false }
                let after=pin.frame
                return hypot(after.midX-before.midX,after.midY-before.midY)>35
            },object:nil
        )
        guard XCTWaiter.wait(for:[moved],timeout:4) == .completed else { throw failed("An empty draft pin didn't move") }
        log("Draft pin moved; typing next")
        let words = safari.webViews.textViews.firstMatch
        try tap(words,"Focus comment editor")
        words.typeText(marker)
        guard (words.value as? String)?.contains(marker) == true else { throw failed("Editor did not receive comment") }
        guard post.isEnabled else { throw failed("Post stayed disabled after typing") }
        try tapSubmit(post,"Post pinned comment")
        try require(webButton("Your comments"),"No browser-local receipt after posting")
        log("Create receipt appeared after posting")
    }

    private func typeEditedText(_ newWords: String) throws {
        try tap(webButton("Edit"), "Edit receipt")
        let words = safari.webViews.textViews.firstMatch
        try tap(words, "Focus existing comment")
        words.typeText(newWords)
        try tapSubmit(webButton("Save comment"), "Save comment edit")
        let saved = find("Saved")
        try require(saved, "No server-confirmed edit acknowledgement")
        log("Server-confirmed edit acknowledgement")
    }

    private func exercise(_ mode: String) throws {
        let token = "Safari\(mode)\(UUID().uuidString.prefix(6).lowercased())"
        log("BEGIN \(mode) fixture \(token)")
        try phase("\(mode) / pinned Post") { try startPinnedDraft(token) }
        try phase("\(mode) / reload and edit") {
            try reload()
            try openReceipt(token)
            try typeEditedText(" checked")
        }
        try phase("\(mode) / Undo then delete") {
            try tap(webButton("Delete"), "Stage deletion")
            try tap(webButton("Undo"), "Undo deletion")
            try require(find("Comment restored."), "Undo did not restore the receipt")
            try reload()
            try openReceipt("checked")
            guard safari.webViews.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "checked")).firstMatch.exists else {
                throw failed("Edited comment is missing after reload")
            }
            try tap(webButton("Delete"), "Delete permanently after Undo window")
            let undo = webButton("Undo")
            try require(undo, "Undo window never appeared on final delete")
            try require(find("Comment deleted."), "No server-confirmed delete acknowledgement", timeout: 18)
            try reload()
            let mine = webButton("Your comments")
            if mine.exists {
                try tap(mine, "Check no receipt after reload")
                let row = safari.webViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", token)).firstMatch
                guard !row.exists else { throw failed("Deleted receipt still present after reload") }
                let close = webButton("Close sent comment")
                if close.exists { try tap(close, "Close comment list") }
            }
            log("Server-confirmed deletion persisted after reload")
        }
        log("PASS \(mode)")
    }

    private func fixtureURL() throws -> String {
        guard let value=ProcessInfo.processInfo.environment["UNBOUND_SAFARI_FIXTURE_URL"],
              let url=URL(string:value), url.scheme=="http", url.host=="127.0.0.1", url.port != nil else {
            throw failed("The Safari fixture must be an explicit loopback URL")
        }
        return value
    }

    private func fixtureMarker() throws -> String {
        guard let marker = ProcessInfo.processInfo.environment["UNBOUND_SAFARI_FIXTURE_MARKER"],
              marker.hasPrefix("Safari guest comment test ") else {
            throw failed("The Safari fixture marker is missing")
        }
        return marker
    }

    private func fixturePage(_ marker: String) -> XCUIElement {
        find(marker, type: .staticText)
    }

    private func requireFixturePage(_ marker: String) throws {
        try require(fixturePage(marker),
                    "Safari isn't showing the synthetic guest-comment page")
        let address = safari.textFields.matching(NSPredicate(
            format:"label ==[c] %@ AND value CONTAINS %@", "Address", "127.0.0.1"
        )).firstMatch
        try require(address,"The active Safari tab isn't on loopback")
    }

    func testFixtureNormal() throws {
        _ = try fixtureURL()
        safari.activate()
        let normal = safari.otherElements.matching(NSPredicate(format:"identifier CONTAINS %@", "IsPrivate=false")).firstMatch
        try require(normal,"Safari was not in a normal tab")
        try requireFixturePage(fixtureMarker())
        try exercise("Normal")
    }

    func testFixturePrivate() throws {
        _ = try fixtureURL()
        safari.activate()
        let marker = try fixtureMarker()
        try require(privateDocument, "Safari did not enter a real private tab")
        try requireFixturePage(marker)
        log("Verified Safari Private Browsing")
        try exercise("Private")
    }
}

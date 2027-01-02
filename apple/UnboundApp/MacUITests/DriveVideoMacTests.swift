import XCTest

@MainActor
final class DriveVideoMacTests: XCTestCase {
    func testDriveVideoOpensPlaysAndCloses() throws {
        let link = try XCTUnwrap(ProcessInfo.processInfo.environment["OC_TEST_DRIVE_PAIR"],
                                 "Use the isolated Drive video fixture.")
        let app = XCUIApplication()
        app.launchEnvironment["OC_TEST_FILE_KEYCHAIN"] = "1"
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()", "-unbound.setupChecklist.profile", "finished"]
        app.launch()
        app.activate()
        let welcome = app.buttons["welcome.connect"].firstMatch
        if welcome.waitForExistence(timeout: 5) { welcome.click() }

        let field = app.descendants(matching: .any)["server.link"].firstMatch
        if !field.waitForExistence(timeout: 30) {
            print(app.debugDescription)
            XCTFail("The pairing field did not appear.")
            return
        }
        field.click()
        field.typeText(link)
        let confirm = app.descendants(matching: .any)["server.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 15), "The pair button did not appear.")
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: confirm)
        XCTAssertEqual(XCTWaiter().wait(for: [enabled], timeout: 10), .completed, "The pair button stayed disabled.")
        confirm.click()
        let reviewed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pair with OpenCode"), object: confirm)
        if XCTWaiter().wait(for: [reviewed], timeout: 8) == .completed {
            confirm.click()
        }

        if let session = ProcessInfo.processInfo.environment["OC_TEST_DRIVE_SESSION"] {
            let row = app.buttons["session." + session].firstMatch
            if row.waitForExistence(timeout: 8) { row.click() }
        }
        let videoID = ProcessInfo.processInfo.environment["OC_TEST_DRIVE_VIDEO_ID"] ?? "file4"
        let card = app.descendants(matching: .any)["message.drive." + videoID].firstMatch
        if !card.waitForExistence(timeout: 30) {
            print(app.debugDescription)
            XCTFail("The Drive video card did not appear.")
            return
        }
        if !card.isHittable, app.scrollViews.firstMatch.exists {
            app.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -300)
        }
        card.click()

        let preview = app.descendants(matching: .any)["files.preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 30), "The Drive video did not open inside Unbound.")
        let video = app.staticTexts.matching(NSPredicate(format: "label == %@", "Video player")).firstMatch
        if !video.waitForExistence(timeout: 30) {
            print(app.debugDescription)
            XCTFail("The video player did not load.")
            return
        }

        let sheet = app.sheets.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "The preview sheet is missing.")
        sheet.hover()
        let play = app.buttons.matching(NSPredicate(format: "label IN %@",
            ["Play", "Play Video", "Play Movie", "Play movie"])).firstMatch
        func playingNow(_ seconds: TimeInterval) -> Bool {
            let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS[c] %@", "Playing"),
                                                    object: video)
            return XCTWaiter().wait(for: [playing], timeout: seconds) == .completed
        }
        if play.waitForExistence(timeout: 2) {
            play.click()
            _ = playingNow(5)
        } else {
            sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).click()
            if !playingNow(3) {
                app.typeKey(" ", modifierFlags: [])
            }
        }
        XCTAssertTrue(playingNow(10), "The video did not play.")

        let fullScreen = app.buttons.matching(NSPredicate(format: "label == %@ OR identifier == %@",
            "Full Screen", "files.preview.fullscreen")).firstMatch
        XCTAssertTrue(fullScreen.waitForExistence(timeout: 10), "The Full Screen button is missing.")
        fullScreen.click()
        let exitFullScreen = app.buttons["Exit Full Screen"].firstMatch
        XCTAssertTrue(exitFullScreen.waitForExistence(timeout: 10), "Full screen did not open.")
        XCTAssertTrue(playingNow(5), "The video stopped playing in full screen.")
        exitFullScreen.click()
        XCTAssertTrue(exitFullScreen.waitForNonExistence(timeout: 10), "Full screen did not close.")
        XCTAssertTrue(playingNow(5), "The video stopped playing after leaving full screen.")

        fullScreen.click()
        XCTAssertTrue(exitFullScreen.waitForExistence(timeout: 10), "Full screen did not open again.")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(exitFullScreen.waitForNonExistence(timeout: 10), "Escape did not leave full screen.")
        XCTAssertTrue(playingNow(5), "The video stopped playing after Escape.")

        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10), "The preview has no Done button.")
        done.click()
        XCTAssertTrue(done.waitForNonExistence(timeout: 10), "The video preview did not close.")
        XCTAssertEqual(app.state, .runningForeground, "The app stopped after the video closed.")
    }
}

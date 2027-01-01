import Foundation
import Testing
@testable import OpenCodeKit

struct OCGoogleDriveTests {
    private func message(_ id: String, _ type: String, _ content: [OCValue] = []) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": .string(type), "content": .array(content)])
    }

    private func call(_ name: String = "drive_save", _ receipt: OCValue, status: String = "completed") -> OCValue {
        ["type": "tool", "id": "call_1", "name": .string(name),
         "state": ["status": .string(status), "metadata": ["unboundDrive": receipt]]]
    }

    private let saved: OCValue = ["action": "saved", "id": "f1", "name": "demo.mp4", "size": 214_000_000, "folder": "Website",
                                  "url": "https://drive.google.com/file/d/f1/view"]

    @Test func aTurnShowsEachFileOnce() throws {
        let waiting: OCValue = ["action": "waiting", "waiting": "w1", "name": "demo.mp4", "size": 5]
        let rows = try [message("u1", "user"), message("a1", "assistant", [call("drive_save", waiting)]), message("a2", "assistant", [call("drive_save", saved)]),
                        message("a3", "assistant")]
        let files = OCDriveFile.placed(in: rows, shown: ["u1", "a3"], working: false)
        #expect(files.keys.sorted() == ["a3"])
        #expect(files["a3"]?.map(\.id) == ["f1"])
        #expect(files["a3"]?.first?.url?.host() == "drive.google.com")
        #expect(OCDriveFile.placed(in: rows, shown: ["u1", "a3"], working: true).isEmpty)
    }

    @Test func failuresAndOtherToolsShowNothing() throws {
        let rows = try [message("a", "assistant", [call("write", saved), call("drive_save", saved, status: "error"), call("drive_save", .null)])]
        #expect(OCDriveFile.placed(in: rows, shown: ["a"], working: false).isEmpty)
    }

    @Test func heldReceiptKeepsItsWaitingID() throws {
        let receipt: OCValue = ["action": "waiting", "waiting": "w1", "name": "demo.mp4", "held": true]
        let rows = try [message("a", "assistant", [call("drive_save", receipt)])]
        let file = try #require(OCDriveFile.placed(in: rows, shown: ["a"], working: false)["a"]?.first)
        #expect(file.id == "w1" && file.isWaiting && file.isHeld)
    }

    @Test func olderReceiptIsNotHeld() throws {
        let file = try #require(OCDriveFile(["action": "waiting", "waiting": "w1", "name": "demo.mp4"]))
        #expect(file.isWaiting && !file.isHeld)
    }

    @Test func driveNoticeDoesNotMoveExistingFileCards() throws {
        let report = try message("report", "assistant", [call("drive_save", saved)])
        let notice = try OCMessage(raw: ["type": "synthetic", "id": "notice", "metadata": ["source": "unbound.drive"],
                                          "text": "Another upload needs attention."])
        let files = OCDriveFile.placed(in: [report, notice], shown: [report.id, notice.id], working: false)
        #expect(files[report.id]?.map(\.id) == ["f1"])
        #expect(files[notice.id] == nil)
    }

    @Test func readsUploadOutcomes() throws {
        typealias Outcome = OCGoogleDrive.UploadOutcome
        #expect(Outcome(["ok": true, "state": "waiting", "reason": "offline"]) == .waiting)
        #expect(Outcome(["ok": true, "state": "held", "reason": "May already exist"]) == .held("May already exist"))
        #expect(Outcome(["ok": true, "state": "held", "reason": " "]) == .held(nil))
        #expect(Outcome(["ok": true, "state": "discarded"]) == .discarded)
        #expect(Outcome(["ok": true, "state": "gone"]) == .gone)
        let file = try #require(OCDriveFile(saved))
        #expect(Outcome(["ok": true, "state": "saved", "file": saved]) == .saved(file))
        #expect(Outcome(["ok": true, "state": "saved"]) == nil)
        #expect(Outcome(["ok": true, "state": "unknown"]) == nil)
    }

    @Test func onlyGooglesOwnAddressOpens() throws {
        for address in ["https://drive.google.com.example.com/x", "http://drive.google.com/x", "https://me@drive.google.com/x"] {
            var value = saved
            value["url"] = .string(address)
            #expect(try #require(OCDriveFile(value)).url == nil)
        }
    }

    @Test func statusAndFolders() throws {
        let status = try #require(OCGoogleDrive.Status(["state": "signIn", "server": "google-drive", "integrationID": "mcp_1", "waiting": 2,
                                                        "keyPage": "https://console.cloud.google.com/auth"]))
        #expect(status.savesFinished && status.waiting == 2 && status.keyPage != nil)
        #expect(status.held == 0 && status.automaticallyWaiting == 2)
        #expect(OCGoogleDrive.Status(["state": "new"]) == nil)
        #expect(OCGoogleDrive.Place(["state": "none"]) == .later)
        #expect(OCGoogleDrive.Place(["state": "ready", "id": "f", "name": "Site"])?.folder == .init(id: "f", name: "Site"))
        #expect(OCGoogleDrive.Place(["state": "lost", "name": "Site"]) == .lost("Site"))
    }

    @Test func heldUploadsAreNotCountedAsAutomatic() throws {
        let status = try #require(OCGoogleDrive.Status(["state": "connected", "waiting": 3, "held": 2,
                                                        "reason": "May already exist"]))
        #expect(status.waiting == 3 && status.held == 2 && status.automaticallyWaiting == 1)
        #expect(status.reason == "May already exist")
    }

    @Test func savingFinishedWorkDefersTheStatusCallbackUntilTheReadFinishes() throws {
        let previous = try #require(OCGoogleDrive.Status(["state": "connected", "saveFinished": true]))
        let changed = try #require(OCGoogleDrive.Status(["state": "connected", "saveFinished": false]))

        #expect(OCGoogleDrivePage.shouldPublishStatus(changed, previous: previous, afterMutation: false))
        #expect(!OCGoogleDrivePage.shouldPublishStatus(changed, previous: previous, afterMutation: true))
        #expect(!OCGoogleDrivePage.shouldPublishStatus(previous, previous: previous, afterMutation: false))
        #expect(OCGoogleDrivePage.shouldPublishStatus(nil, previous: previous, afterMutation: false))
        #expect(!OCGoogleDrivePage.shouldPublishStatus(nil, previous: previous, afterMutation: true))
    }

    @Test func theDirectoryFindsIt() throws {
        let status = try #require(OCGoogleDrive.Status(["state": "setup"]))
        for (category, search) in [(OCConnectionCategory.all, ""), (.all, "drive"), (.productivity, "google"), (.all, "files")] {
            #expect(status.fits(category, search: search))
        }
        #expect(!status.fits(.developer, search: "") && !status.fits(.all, search: "notion"))
    }
}

import Foundation
import Testing
@testable import OpenCodeKit

struct OCWatchDecisionBookTests {
    private let folder = "/fixture/home"
    private let request: OCValue = ["id": "per_a", "sessionID": "ses_child", "action": "read"]

    @Test func showsNativeDecisionsAndClosesOnlyTheMatchingOwner() {
        var book = OCWatchDecisionBook()
        book.accept(["type": "permission.asked", "location": ["directory": .string(folder)], "data": request])
        book.accept(["type": "form.created", "location": ["directory": .string(folder)],
                     "data": ["form": ["id": "frm_a", "sessionID": "ses_child", "title": "A question"]]])
        #expect(book.rows[folder]?.permissions == [request])
        #expect(book.rows[folder]?.forms?.first?["title"] == "A question")

        book.accept(["type": "permission.replied", "data": ["requestID": "per_a", "sessionID": "ses_elsewhere"]])
        #expect(book.rows[folder]?.permissions == [request])
        book.accept(["type": "permission.replied", "data": ["requestID": "per_a", "sessionID": "ses_child"]])
        book.accept(["type": "form.cancelled", "data": ["id": "frm_a", "sessionID": "ses_child"]])
        #expect(book.rows[folder]?.permissions == [])
        #expect(book.rows[folder]?.forms == [])
    }

    @Test func eventsDuringSnapshotOverrideAnOlderFolderRead() {
        var book = OCWatchDecisionBook()
        book.beginSnapshot()
        book.accept(["type": "permission.replied", "data": ["requestID": "per_a", "sessionID": "ses_child"]])
        book.accept(["type": "form.created", "location": ["directory": .string(folder)],
                     "data": ["form": ["id": "frm_a", "sessionID": "ses_idle"]]])
        book.merge(.init(permissions: [request], forms: []), in: folder)
        book.endSnapshot()
        #expect(book.rows[folder]?.permissions == [])
        #expect(book.rows[folder]?.forms?.first?["sessionID"] == "ses_idle")
    }

    @Test func folderShutdownAndNewFolderEventsSurviveTheInitialInventory() {
        var book = OCWatchDecisionBook()
        book.beginSnapshot()
        book.merge(.init(permissions: [request]), in: folder)
        book.accept(["type": "location.shutdown", "location": ["directory": .string(folder)]])
        book.merge(.init(permissions: [request]), in: folder)
        book.accept(["type": "permission.asked", "location": ["directory": "/fixture/new"], "data": request])
        book.retain(folders: [folder])
        book.endSnapshot()
        #expect(book.rows[folder] == nil)
        #expect(book.rows["/fixture/new"]?.permissions == [request])
    }

    @Test func partialSnapshotOnlyRetriesTheMissingKind() {
        var book = OCWatchDecisionBook()
        let form: OCValue = ["id": "frm_a", "sessionID": "ses_child"]
        book.merge(.init(permissions: [request], forms: [form]), in: folder)
        let partial = OCWatchDecisionRows(permissions: [], forms: nil)
        book.merge(partial, in: folder)
        #expect(partial.missing([.permission, .form]) == [.form])
        #expect(book.rows[folder]?.permissions == [])
        #expect(book.rows[folder]?.forms == [form])
        #expect(book.permissionIDs(for: "ses_child").isEmpty)
    }

    @Test func openingOneAlertRequestKeepsOtherRowsAndReplacesAnOlderFolder() {
        var book = OCWatchDecisionBook()
        let other: OCValue = ["id": "per_b", "sessionID": "ses_child", "action": "edit"]
        book.merge(.init(permissions: [other], forms: nil), in: folder)
        book.open(.permission, in: "/fixture/other", item: request, since: book.revision)
        #expect(book.rows[folder]?.permissions == [other])
        #expect(book.rows["/fixture/other"]?.permissions == [request])
        book.open(.permission, in: folder, item: request, since: book.revision)
        #expect(book.rows[folder]?.permissions == [other, request])
        #expect(book.rows["/fixture/other"]?.permissions == [])
    }

    @Test func requestOpenedFromAnAlertSurvivesSnapshotMergeAndRetain() {
        var book = OCWatchDecisionBook()
        book.beginSnapshot()
        book.open(.permission, in: folder, item: request, since: book.revision)
        book.merge(.init(permissions: [], forms: nil), in: folder)
        book.endSnapshot()
        #expect(book.rows[folder]?.permissions == [request])

        book.beginSnapshot()
        book.open(.permission, in: folder, item: request, since: book.revision)
        book.retain(folders: ["/elsewhere"])
        book.merge(.init(permissions: [], forms: nil), in: "/elsewhere")
        book.endSnapshot()
        #expect(book.rows[folder]?.permissions == [request])
    }

    @Test func aRequestOutsideTheLoadedFoldersIsNotKept() {
        var book = OCWatchDecisionBook()
        // Nothing would ever read such a row again, so it could show an answered request forever.
        book.open(.permission, in: "", item: request, since: book.revision)
        book.retain(folders: [folder])
        #expect(book.rows[""] == nil)
        #expect(book.permissionIDs(for: "ses_child").isEmpty)
    }

    @Test func watchQuestionsKeepTheirFolderAndWaitForRevealedFollowUps() throws {
        #expect(OCWatchQuestionFlow.answerDirectory(sessionID: "global", folder: "/work") == "/work")
        #expect(OCWatchQuestionFlow.answerDirectory(sessionID: "ses_1", folder: "/work") == nil)

        let raw: OCValue = ["title": "Questions", "fields": [
            ["key": "mode", "type": "string", "title": "Mode", "options": [["value": "custom", "label": "Custom"]]],
            ["key": "detail", "type": "string", "title": "Detail", "when": [["key": "mode", "op": "eq", "value": "custom"]]]
        ]]
        let form = OCFormData(raw: raw)
        var answers = OCFormAnswers(form: form)
        answers.strings["mode"] = "custom"
        #expect(!OCWatchQuestionFlow.shouldAutoSend(form, answers: answers))
        answers.strings["detail"] = "More"
        #expect(!OCWatchQuestionFlow.shouldAutoSend(form, answers: answers))

        let single = OCFormData(raw: ["fields": [["key": "count", "type": "integer", "title": "Count"]]])
        var counted = OCFormAnswers(form: single)
        counted.strings["count"] = "three"
        #expect(!OCWatchQuestionFlow.shouldAutoSend(single, answers: counted))
        counted.strings["count"] = "3"
        #expect(OCWatchQuestionFlow.shouldAutoSend(single, answers: counted))

        let global: OCValue = ["sessionID": "global", "title": "Questions",
                               "metadata": ["kind": "mcp-elicitation", "message": "Pick a folder to save to",
                                            "server": "drive"],
                               "fields": [["key": "folder", "type": "string", "title": "Folder"]]]
        let folder = "/work/projects/alpha"
        let shown = OCServiceQuestion.reloaded(global, sessionID: "global", directory: folder)
        #expect(shown["location"]["directory"].string == folder && shown["title"].string == "Pick a folder to save to")
        let reloaded = OCServiceQuestion.reloaded(shown, sessionID: "global", directory: folder)
        #expect(reloaded["location"]["directory"].string == folder && reloaded["title"].string == "Pick a folder to save to")
        let restored = OCServiceQuestion.reloaded(global, sessionID: "global", directory: folder)
        #expect(restored["location"]["directory"].string == folder && restored["title"].string == "Pick a folder to save to")
    }

    @Test func aPausedVisitCancelsReadsAndDoesNotStartQueuedLookups() async {
        let (started, marks) = AsyncStream.makeStream(of: String.self)
        let queue = OCWatchLookups { id in
            marks.yield(id)
            try? await Task.sleep(for: .seconds(5))
            return nil
        }
        let callers = Task {
            await withTaskGroup(of: Void.self) { group in
                for i in 0..<12 { group.addTask { _ = await queue.session("task-\(i)") } }
            }
        }
        var reads = started.makeAsyncIterator()
        for _ in 0..<4 { #expect(await reads.next() != nil) }
        await queue.cancel()
        await callers.value
        marks.finish()
        #expect(await reads.next() == nil)
    }

    @Test func aRequestReadBeforeAnInterruptionIsNotTrustedAfterIt() {
        let folder = "/fixture/app"
        let request: OCValue = ["id": "per_a", "sessionID": "ses_task"]
        var book = OCWatchDecisionBook()
        let before = book.revision
        book.interrupt(owner: "ses_other")
        let unrelated = book.open(.permission, in: folder, item: request, since: before)
        #expect(unrelated, "Another chat's interruption changes nothing.")

        let again = book.revision
        book.interrupt(owner: "ses_task")
        #expect(book.permissionIDs(for: "ses_task") == ["per_a"], "An interruption alone settles nothing.")
        let stale = book.open(.permission, in: folder, item: request, since: again)
        #expect(!stale)
        // The same request, read again afterwards, is live.
        let live = book.open(.permission, in: folder, item: request, since: book.revision)
        #expect(live)
    }
    @Test func lookupDoesNotResurrectARequestClosedWhileItRan() {
        var book = OCWatchDecisionBook()
        let before = book.revision
        book.accept(["type": "permission.replied", "data": ["requestID": "per_a", "sessionID": "ses_child"]])
        let stale = book.open(.permission, in: folder, item: request, since: before)
        #expect(!stale)
        #expect(book.rows.isEmpty)

        var fresh = OCWatchDecisionBook()
        let opened = fresh.open(.permission, in: folder, item: request, since: fresh.revision)
        #expect(opened)
        #expect(fresh.rows[folder]?.permissions == [request])
    }

    @Test func lookupKeepsANewerOpenEvent() {
        var book = OCWatchDecisionBook()
        let before = book.revision
        let newer: OCValue = ["id": "per_a", "sessionID": "ses_child", "action": "edit"]
        book.accept(["type": "permission.asked", "location": ["directory": .string(folder)], "data": newer])
        let stale = book.open(.permission, in: folder, item: request, since: before)
        #expect(!stale)
        #expect(book.rows[folder]?.permissions?.first?["action"] == "edit")
    }

    @Test func lookupDoesNotReopenIntoARemovedFolder() {
        var book = OCWatchDecisionBook()
        let before = book.revision
        book.accept(["type": "location.shutdown", "location": ["directory": .string(folder)]])
        let opened = book.open(.permission, in: folder, item: request, since: before)
        #expect(!opened)
        #expect(book.rows.isEmpty)
    }

}

@Suite("Watch folder sweep")
struct OCWatchSweepTests {
    @Test func pendingFoldersDoNotStarveOtherFoldersInABoundedSweep() {
        let now = ContinuousClock.now
        let pending = Set((0..<12).map { "/fixture/pending-\($0)" })
        let quiet = "/fixture/quiet"
        var remaining = pending.union([quiet])
        var readAt: [String: ContinuousClock.Instant] = [:]
        var sweeps = 0
        while !remaining.isEmpty && sweeps < 3 {
            let order = OCWatchReads.sweepOrder(Array(remaining), open: nil, pending: pending,
                                                readAt: readAt, now: now)
            let batch = Array(order.prefix(8))
            #expect(batch.count == min(8, remaining.count))
            remaining.subtract(batch)
            for folder in batch { readAt[folder] = now.advanced(by: .seconds(Double(sweeps + 1))) }
            sweeps += 1
        }
        #expect(remaining.isEmpty)
        #expect(sweeps == 2)
        #expect(readAt[quiet] != nil)
    }

    @Test func openChatFolderComesBeforeOlderFolders() {
        let now = ContinuousClock.now
        let order = OCWatchReads.sweepOrder(["/fixture/a", "/fixture/b"], open: "/fixture/b",
                                            pending: [], readAt: ["/fixture/a": now - .seconds(30)],
                                            now: now)
        #expect(order == ["/fixture/b", "/fixture/a"])
    }
}

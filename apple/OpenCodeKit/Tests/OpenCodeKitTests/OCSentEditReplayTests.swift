import Foundation
import Testing
@testable import OpenCodeKit

struct OCSentEditReplayTests {
    private static let fixtureEpoch = 1_800_000_000_000

    @Test(arguments: [false, true])
    func aSteeredCorrectionReplacesItsOriginalInHistory(batchedTools: Bool) throws {
        let rows = try steeringRows(batchedTools: batchedTools)
        let shown = Set(rows.filter(\.hasConversationContent).map(\.id))
        let chat = OCInternalMessages.items(in: rows, shown: shown)
        let messages = chat.compactMap(\.displayedMessage)
        let watch = WatchTranscript(rows: rows).lines

        #expect(messages.map(\.id) == ["msg_edit", "msg_reply"])
        #expect(messages.first?.ownText == "Water the garden.")
        #expect(chat.first?.id == "msg_original" && chat.first?.edited == true)
        #expect(watch.map(\.text) == ["Water the garden.", "I’ve updated the plan."])
        #expect(watch.first?.edited == true)
    }

    @Test func aCorrectionFromTheNewestPageStaysVisibleWhenTheOriginalPageArrives() throws {
        let rows = try steeringRows(visibleStep: true)
        let recent = Array(rows.dropFirst(2))
        #expect(watchWords(recent) == ["Water the garden.", "I’ve updated the plan."])
        #expect(watchWords(OCHistoryPage.prepend(Array(rows.prefix(2)), to: recent)) ==
                ["Water the garden.", "I started.", "I’ve updated the plan."])
    }

    @Test func aMissingOrDeletedCorrectionLeavesTheOriginalVisible() throws {
        let rows = try steeringRows(visibleStep: true)
        #expect(watchWords(Array(rows.prefix(2))) == ["Water the flowers.", "I started."])
        #expect(WatchTranscript(rows: rows, removedIDs: ["msg_edit"]).lines.map(\.text) ==
                ["Water the flowers.", "I started.", "I’ve updated the plan."])
        #expect(WatchTranscript(rows: rows, removedIDs: ["msg_original"]).lines.map(\.text) ==
                ["I started.", "Water the garden.", "I’ve updated the plan."])
    }

    @Test func aCachedWatchLineDoesNotBringBackTheOldVersion() throws {
        let rows = try steeringRows(visibleStep: true)
        let copy = WatchTranscript(rows: Array(rows.prefix(2))).lines
        let recent = WatchTranscript(rows: [try user("msg_bridge", "A later request.")] + rows.dropFirst(2), hasEarlier: true)
        let earlier = copy + [WatchLine(id: "msg_bridge", mine: true, text: "A later request.")]
        #expect(recent.lines(over: earlier, visibilityConfirmed: true).map(\.text) ==
                ["Water the garden.", "I started.", "A later request.", "I’ve updated the plan."])
    }

    @Test func aReopenedWatchSnapshotKeepsTheEditMarker() throws {
        let rows = try steeringRows()
        let session = try OCSession(raw: ["id": "ses_fixture", "location": ["directory": "/fixture"]])
        var copy = OCWatchSnapshot()
        copy.save(lines: WatchTranscript(rows: rows).recent, in: session)
        let reopened = try JSONDecoder().decode(OCWatchSnapshot.self, from: JSONEncoder().encode(copy))
        #expect(reopened.lines(in: session).first?.edited == true)
    }

    @Test func aPartialReopenKeepsTheLinesBetweenOriginalAndEdit() throws {
        let rows = try steeringRows(visibleStep: true)
        let saved = WatchTranscript(rows: rows).recent
        let newest = WatchTranscript(rows: Array(rows.dropFirst(2)), hasEarlier: true)
        #expect(newest.lines(over: saved, visibilityConfirmed: true).map(\.text) ==
                ["Water the garden.", "I started.", "I’ve updated the plan."])
    }

    @Test func watchBackfillUpdatesTheAlreadyEditedSlotAgain() throws {
        let rows = try steeringRows(visibleStep: true)
        let saved = WatchTranscript(rows: rows).recent
        let last = try user("msg_last",
                            "Edited message. This replaces my earlier message, so follow this version and not the old one. The old one said:\n> Water the garden.\n\nWater only the roses.",
                            metadata: [OCSessionClient.ownerKey: true, OCCorrection.key: ["messageID": "msg_edit"]])
        let newest = WatchTranscript(rows: Array(rows.dropFirst(2)) + [last], hasEarlier: true)
        #expect(newest.lines(over: saved, visibilityConfirmed: true).map(\.text) ==
                ["Water only the roses.", "I started.", "I’ve updated the plan."])
    }

    @Test func watchCacheCanOverlapOnlyTheCorrection() throws {
        let rows = try steeringRows(visibleStep: true)
        let saved = WatchTranscript(rows: Array(rows.prefix(3))).recent
        let latest = WatchTranscript(rows: Array(rows.dropFirst(2)), hasEarlier: true)
        #expect(latest.lines(over: saved, visibilityConfirmed: true).map(\.text) ==
                ["Water the garden.", "I started.", "I’ve updated the plan."])
    }

    @Test func watchCacheCannotBringBackARevertedCorrection() throws {
        let rows = try steeringRows(visibleStep: true)
        let old = try user("msg_second", "Wash the car.", created: Self.fixtureEpoch + 10)
        let edit = OCCorrection(messageID: old.id, text: "Wash the car.", date: nil)
        let reverted = try user("msg_reverted", edit.prompt("Wash the truck."),
                                metadata: [OCSessionClient.ownerKey: true, OCCorrection.key: edit.metadata], created: Self.fixtureEpoch + 7_000)
        let saved = WatchTranscript(rows: [rows[0], old, rows[1], rows[2], reverted]).recent
        let latest = WatchTranscript(rows: [rows[2]], hasEarlier: true)
        #expect(latest.lines(over: saved, visibilityConfirmed: true).map(\.text) == ["Water the garden.", "I started."])
    }

    @Test func watchCacheCanFollowAnEditThroughADeletedMiddleVersion() throws {
        let rows = try steeringRows(visibleStep: true)
        let earlier = [rows[0], try user("msg_bridge", "An independent request.")]
        let saved = WatchTranscript(rows: earlier).recent
        let last = try user("msg_last",
                            "Edited message. This replaces my earlier message, so follow this version and not the old one. The old one said:\n> Water the garden.\n\nWater only the roses.",
                            metadata: [OCSessionClient.ownerKey: true, OCCorrection.key: ["messageID": "msg_edit"]])
        let tail = [earlier[1], rows[2], last, rows[3]]
        let savedAfterFirstEdit = WatchTranscript(rows: earlier + [rows[2]]).recent
        for removed: Set<String> in [[], ["msg_edit"]] {
            let latest = WatchTranscript(rows: tail, hasEarlier: true, removedIDs: removed)
            for copy in [saved, savedAfterFirstEdit] {
                #expect(latest.lines(over: copy, visibilityConfirmed: true).map(\.text) ==
                        ["Water only the roses.", "An independent request.", "I’ve updated the plan."])
            }
        }
    }

    @Test func aClippedWatchCopyCanStillVerifyTheOriginalQuote() throws {
        let words = String(repeating: "A long owner prompt. ", count: 80)
        let original = try user("msg_original", words)
        let bridge = try user("msg_bridge", "An independent request.")
        let edit = OCCorrection(messageID: original.id, text: words, date: nil)
        let correction = try user("msg_edit", edit.prompt("Shorter updated request."),
                                  metadata: [OCSessionClient.ownerKey: true, OCCorrection.key: edit.metadata])
        let session = try OCSession(raw: ["id": "ses_fixture", "location": ["directory": "/fixture"]])
        var copy = OCWatchSnapshot()
        copy.save(lines: WatchTranscript(rows: [original, bridge]).recent, in: session)
        let saved = copy.lines(in: session)
        try #require(saved.first?.text.utf8.count != words.utf8.count)
        let latest = WatchTranscript(rows: [bridge, correction], hasEarlier: true)
        #expect(latest.lines(over: saved, visibilityConfirmed: true).map(\.text) ==
                ["Shorter updated request.", "An independent request."])
    }

    @Test func unrelatedMessagesAreNeverHiddenByCorrectionMetadataAlone() throws {
        let original = try user("msg_original", "Water the flowers.")
        let mark: OCValue = [OCSessionClient.ownerKey: true, OCCorrection.key: ["messageID": "msg_original"]]
        let envelope = "Edited message. This replaces my earlier message, so follow this version and not the old one. The old one said:\n> Prune the roses.\n\nWater the garden."
        let rows = [original, try user("msg_plain", "A separate request.", metadata: mark),
                    try user("msg_wrong_quote", envelope, metadata: mark),
                    try user("msg_external", envelope.replacingOccurrences(of: "Prune the roses.", with: "Water the flowers."),
                             metadata: [OCCorrection.key: ["messageID": "msg_original"]])]
        #expect(WatchTranscript(rows: rows).lines.map(\.id) == rows.map(\.id))
    }

    @Test func aSecondEditKeepsTheFirstSlotWithoutMovingAnIndependentMessage() throws {
        var rows = try steeringRows(visibleStep: true)
        let unrelated = try user("msg_unrelated", "Bring the watering can.")
        let second = try user("msg_second_edit",
                              "Edited message. This replaces my earlier message, so follow this version and not the old one. The old one said:\n> Water the garden.\n\nWater only the roses.",
                              metadata: [OCSessionClient.ownerKey: true, OCCorrection.key: ["messageID": "msg_edit"]])
        rows.append(contentsOf: [unrelated, second])
        #expect(watchWords(rows) == ["Water only the roses.", "I started.", "I’ve updated the plan.", "Bring the watering can."])
        #expect(WatchTranscript(rows: rows, removedIDs: ["msg_edit"]).lines.map(\.text) == watchWords(rows))
    }

    @Test func aCorrectionKeepsIndependentAnchorsAtTheirNativePosition() throws {
        let rows = try steeringRows(visibleStep: true)
        let shown = Set(rows.filter(\.hasConversationContent).map(\.id))
        let items = OCInternalMessages.items(in: rows, shown: shown, keeping: ["msg_edit"])
        let kept = try #require(items.first { $0.id == "msg_edit" })
        #expect(kept.displayedMessage == nil)
        #expect(items.first?.displayedMessage?.id == "msg_edit")
        let range = OCTranscriptSpan.part(.init(last: "msg_edit"), of: items, rows: rows).range
        #expect(items[range].map(\.id) == ["msg_original", "msg_started", "msg_edit"])
        let unpinned = OCInternalMessages.items(in: rows, shown: shown)
        let inherited = OCTranscriptSpan.part(.init(last: "msg_edit"), of: unpinned, rows: rows).range
        #expect(unpinned[inherited].map(\.id) == ["msg_original", "msg_started"])
    }

    @Test func aDeletedMiddleVersionCannotBringBackTheOriginalInChat() throws {
        let rows = try steeringRows(visibleStep: true)
        let last = try user("msg_last",
                            "Edited message. This replaces my earlier message, so follow this version and not the old one. The old one said:\n> Water the garden.\n\nWater only the roses.",
                            metadata: [OCSessionClient.ownerKey: true, OCCorrection.key: ["messageID": "msg_edit"]])
        let all = rows + [last]
        let visible = all.filter { $0.id != "msg_edit" }
        let shown = Set(visible.filter(\.hasConversationContent).map(\.id))
        let projection = OCInternalMessages.project(in: visible, shown: shown, removed: ["msg_edit"], correctionHistory: all)
        #expect(projection.items.compactMap(\.displayedMessage).map(\.id) == ["msg_last", "msg_started", "msg_reply"])
    }

    private func watchWords(_ rows: [OCMessage]) -> [String] { WatchTranscript(rows: rows).lines.map(\.text) }

    private func user(_ id: String, _ words: String, metadata: OCValue = .null, created: Int? = nil) throws -> OCMessage {
        var raw: OCValue = ["id": .string(id), "type": "user", "text": .string(words), "metadata": metadata]
        if let created { raw["time"] = ["created": .number(Decimal(created))] }
        return try OCMessage(raw: raw)
    }

    private func steeringRows(batchedTools: Bool = false, visibleStep: Bool = false) throws -> [OCMessage] {
        let created = Self.fixtureEpoch
        let delay = batchedTools ? 30_000 : 5_000
        let original = "Water the flowers."
        let owner: OCValue = [OCSessionClient.ownerKey: true, "unbound.quickAction": true, "unbound.moreProactive": true]
        let correction = OCCorrection(messageID: "msg_original", text: original,
                                      date: Date(timeIntervalSince1970: Double(created) / 1_000))
        var metadata = owner
        metadata[OCCorrection.key] = correction.metadata
        let tool: OCValue = ["type": "tool", "name": "read", "state": ["status": "completed"]]
        let thinking: OCValue = ["type": "reasoning", "text": "Fixture reasoning."]
        let stepParts: [OCValue] = visibleStep ? [["type": "text", "text": "I started."]]
            : batchedTools ? [thinking, tool, tool] : [tool]
        let answer: OCValue = ["type": "text", "text": "I’ve updated the plan."]
        // Synthetic turns cover a hidden or visible tool step, a correction, and a final response followed by idle.
        let rows: [OCValue] = [
            ["id": "msg_original", "type": "user", "text": .string(original), "metadata": owner,
             "time": ["created": .number(Decimal(created))]],
            ["id": "msg_started", "type": "assistant", "finish": "tool-calls",
             "content": .array(stepParts),
             "time": ["created": .number(Decimal(created + 1_000)), "completed": .number(Decimal(created + delay - 500))]],
            ["id": "msg_edit", "type": "user", "metadata": metadata, "time": ["created": .number(Decimal(created + delay))],
             "text": .string(correction.prompt("Water the garden."))],
            ["id": "msg_reply", "type": "assistant", "finish": "stop",
             "content": .array(batchedTools ? [answer] : [thinking, answer])],
            ["id": "msg_idle", "type": "idle", "outcome": "succeeded"],
        ]
        return try rows.map(OCMessage.init(raw:))
    }
}

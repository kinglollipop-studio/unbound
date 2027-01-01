import Foundation
import Testing
@testable import OpenCodeKit

private let first: OCValue = [
    "revision": 1, "serverUpdatedTime": 1720, "title": "Trail guide", "entry": "index.html",
    "sessionID": "ses_maker", "options": [], "status": "approved", "decisionID": "msg_approved"
]
private let second: OCValue = [
    "revision": 2, "serverUpdatedTime": 1721, "title": "Trail guide", "entry": "index.html",
    "sessionID": "ses_maker", "options": [["label": "Scenic", "path": "wide.html"], ["label": "Compact", "path": "small.html"]],
    "status": "pending"
]

@Test func aMockupDecisionOnlyAppliesToTheVersionSeenInThePreview() throws {
    let listing = OCMockupReview.Index(["latestRevision": 2, "revisions": .array([first, second])], session: "ses_maker")
    let past = try #require(listing.versions.first)
    #expect(past.status == .approved)
    #expect(past.label == "Approved · v1")
    #expect(listing.current(updated: 1720) == nil)
    let current = try #require(listing.current(updated: 1721))
    #expect(current.status == .pending)
    #expect(current.label == "Needs you · Version 2")
    #expect(current.canApprove(choice: nil, path: "index.html") == false)
    #expect(current.canApprove(choice: "Scenic", path: "small.html") == false)
    #expect(current.canApprove(choice: "Scenic", path: "wide.html"))
    #expect(listing.current(updated: 1722) == nil)
}

@Test func ordinaryArtifactsAndUnverifiableReviewsHaveNoDecision() {
    #expect(OCMockupReview.Index(.null, session: "ses_maker").versions.isEmpty)
    #expect(OCMockupReview.Index(["revisions": .array([first])], session: "ses_someone_else").versions.isEmpty)
    #expect(OCMockupReview.Index(["latestRevision": 3, "revisions": .array([first, second])], session: "ses_maker")
        .current(updated: 1721) == nil)
    var broken = second
    broken["options"] = [["label": "Scenic", "path": "../wide.html"]]
    #expect(OCMockupReview.Index(["latestRevision": 2, "revisions": .array([broken])], session: "ses_maker").versions.isEmpty)
}

@Test func aReaderOpenedFromAQuestionOnlyAdmitsItsMatchingPendingRevision() throws {
    let description = "Build version 2?"
    var pending = second
    pending["question"] = .string(description)
    let content: OCValue = ["data": ["info": ["id": "art_trail", "provider": "local", "entry": "index.html",
                                             "sessionID": "ses_maker", "time": ["updated": 1721]]],
                            "location": ["directory": "/fixture"]]
    let place = try #require(OCMockupReview.Location(content, artifact: "art_trail"))
    let waiting = OCMockupReview.Index(["latestRevision": 2, "revisions": .array([first, pending])], session: place.session)
    let request = OCMockupReview.Question.Opening(author: place.session, description: description)
    #expect(request.target(in: waiting, at: place)?.version == 2)
    #expect(OCMockupReview.Question.Opening(author: "ses_other", description: description).target(in: waiting, at: place) == nil)
    #expect(OCMockupReview.Question.Opening(author: place.session, description: "Older review").target(in: waiting, at: place) == nil)
    pending["status"] = "approved"
    pending["decisionID"] = "msg_answered"
    let answered = OCMockupReview.Index(["latestRevision": 2, "revisions": .array([first, pending])], session: place.session)
    #expect(answered.current(updated: 1721)?.status == .approved)
    #expect(request.target(in: answered, at: place) == nil)
}

@Test func aReviewArchiveReadsItsOwnAssetsAndRejectsAnythingAbsent() async throws {
    let archive = try #require(OCMockupReview.Archive([
        "found": true, "artifactID": "art_trail", "revision": 1,
        "files": ["index.html": "Old draft"],
        "binaryFiles": ["trail.png": ["base64": "AQID", "bytes": 3]]
    ], artifact: "art_trail", version: 1))
    #expect(try await archive.read("index.html") == Data("Old draft".utf8))
    #expect(try await archive.read("trail.png") == Data([1, 2, 3]))
    await #expect(throws: (any Error).self) { try await archive.read("new-only.png") }
    #expect(OCMockupReview.Archive(["found": true, "revision": 2], artifact: "art_trail", version: 1) == nil)
}

@Test func aWholePageNoteUsesTheSameNativeCommentsMessageWithVersion() throws {
    let part = OCArtifactPart.wholePage("index.html")
    #expect(part.sentence == "The whole page")
    let sent = OCSentComments(title: "Trail guide · v1", notes: [.init(part: part, text: "Use miles")], publication: "art_trail")
    let words = "My comments on the artifact “Trail guide · v1” (art_trail):\n\n1. The whole page: Use miles"
    #expect(sent.prompt == words)
    #expect(OCSentComments.read(["metadata": [OCSentComments.key: sent.metadata]], text: words) == sent)
}
@Test @MainActor func aLostReviewFeedbackReceiptKeepsItsOriginalVersionOnRetry() async throws {
    let item = try #require(OCArtifactItem(published: [
        "id": .string("art_" + UUID().uuidString), "entry": "index.html", "title": "Trail guide", "sessionID": "ses_maker"
    ], workspace: nil))
    let profile = UUID().uuidString
    let draftFile = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: draftFile) }
    let first = OCMockupReview.Target(artifact: item.pinID, directory: "/fixture", version: 1, updated: 1720, decisionID: nil)
    let next = OCMockupReview.Target(artifact: item.pinID, directory: "/fixture", version: 2, updated: 1721, decisionID: nil)
    let draft = OCArtifactComments(item, profile: profile)
    draft.beginReview(first)
    draft.choose(.wholePage("index.html"))
    draft.text = "Use miles"
    draft.add()
    var admittedID: String?
    #expect(await !draft.send(title: "Trail guide · v1", files: [:], review: first, chat: { "ses_maker" }) { pending in
        admittedID = pending.messageID
        throw OCError("Receipt lost")
    })
    let reopened = OCArtifactComments(item, profile: profile)
    reopened.open(0)
    reopened.choose(.wholePage("wrong.html"))
    reopened.remove()
    reopened.beginReview(next, movingDraft: true)
    #expect(reopened.part == nil)
    #expect(reopened.notes.map(\.text) == ["Use miles"])
    #expect(reopened.draftReview == first)
    var retried: OCArtifactComments.Submission?
    let accepted = await reopened.send(title: "Trail guide · v2", files: [:], review: next, chat: { "ses_other" }) { pending in
        retried = pending
    }
    #expect(accepted)
    #expect(retried?.messageID == admittedID)
    #expect(retried?.sessionID == "ses_maker")
    #expect(retried?.comments.title == "Trail guide · v1")
    #expect(retried?.review == first)
    #expect(reopened.notes.isEmpty)
}
@Test func aMockupReviewQuestionOpensOnlyItsNamedNativeArtifact() throws {
    let form: OCValue = [
        "sessionID": "ses_maker", "title": "Questions",
        "metadata": ["kind": "question", "tool": ["id": "call_1"]],
        "fields": [["key": "q0", "title": "Mockup review", "type": "string",
                    "description": "Build version 2 of Trail guide as shown?\n\nOpen mockup: /api/experimental/artifacts/art_trail/view/"]]
    ]
    let review = try #require(OCMockupReview.Question(form))
    #expect(review.words == "Build version 2 of Trail guide as shown?")
    #expect(review.url.absoluteString == "unbound-artifact://open/api/experimental/artifacts/art_trail/view/")
    var unrelated = form
    unrelated["metadata"]["kind"] = "external"
    #expect(OCMockupReview.Question(unrelated) == nil)
    var wrongLink = form
    wrongLink["fields"] = [["key": "q0", "title": "Mockup review", "type": "string",
                            "description": "Build version 2?\n\nOpen mockup: https://elsewhere.example/view/"]]
    #expect(OCMockupReview.Question(wrongLink) == nil)
}

@Test @MainActor func draftsWrittenOnOneReviewCannotQuietlyBecomeFeedbackOnTheNext() throws {
    let id = "art_" + UUID().uuidString
    let item = try #require(OCArtifactItem(published: [
        "id": .string(id), "entry": "index.html", "title": "Trail guide", "sessionID": "ses_maker"
    ], workspace: nil))
    let profile = UUID().uuidString
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let v1 = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 1, updated: 1720, decisionID: nil)
    let v2 = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 2, updated: 1721, decisionID: nil)
    let draft = OCArtifactComments(item, profile: profile)
    draft.beginReview(v1)
    draft.choose(.wholePage("index.html"))
    draft.text = "Use miles"
    draft.add()

    let reopened = OCArtifactComments(item, profile: profile)
    reopened.beginReview(v2)
    #expect(reopened.draftReview == v1)
    #expect(reopened.notes.map(\.text) == ["Use miles"])

    reopened.beginReview(v2, movingDraft: true)
    #expect(reopened.draftReview == v2)
    #expect(reopened.notes.map(\.text) == ["Use miles"])
}
@Test @MainActor func aDraftStartedBeforeReviewDiscoveryStillBelongsToTheDisplayedPublication() throws {
    let id = "art_" + UUID().uuidString
    let item = try #require(OCArtifactItem(published: [
        "id": .string(id), "entry": "index.html", "title": "Trail guide", "sessionID": "ses_maker"
    ], workspace: nil))
    let profile = UUID().uuidString
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let draft = OCArtifactComments(item, profile: profile)
    draft.beginPicking(publicationUpdated: 1720)
    draft.choose(.wholePage("index.html"))
    draft.text = "Use miles"
    draft.add()

    let reopened = OCArtifactComments(item, profile: profile)
    let v1 = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 1, updated: 1720, decisionID: nil)
    let v2 = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 2, updated: 1721, decisionID: nil)
    #expect(reopened.needsVersionConfirmation(v1) == false)
    #expect(reopened.needsVersionConfirmation(v2))
    reopened.beginReview(v2)
    #expect(reopened.needsVersionConfirmation(v2))
    reopened.beginReview(v2, movingDraft: true)
    #expect(reopened.draftReview == v2)
    #expect(reopened.notes.map(\.text) == ["Use miles"])
}

@Test @MainActor func anUnconfirmedApprovalRemembersTheExactChoiceEvenWithoutComments() throws {
    let id = "art_" + UUID().uuidString
    let item = try #require(OCArtifactItem(published: [
        "id": .string(id), "entry": "index.html", "title": "Trail guide", "sessionID": "ses_maker"
    ], workspace: nil))
    let profile = UUID().uuidString
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let target = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 1, updated: 1720, decisionID: "msg_first")
    let approval = OCMockupReview.Approval(target: target, session: "ses_maker", choice: "Compact")
    try OCArtifactComments(item, profile: profile).saveApproval(approval)

    let reopened = OCArtifactComments(item, profile: profile)
    #expect(reopened.pendingApproval == approval)
    #expect(reopened.notes.isEmpty)
    try reopened.saveApproval(nil)
    #expect(OCArtifactComments(item, profile: profile).pendingApproval == nil)
}
@Test @MainActor func aConfirmedUnsentReviewUnlocksTheNotesWithoutMovingThem() async throws {
    let id = "art_" + UUID().uuidString
    let item = try #require(OCArtifactItem(published: [
        "id": .string(id), "entry": "index.html", "title": "Trail guide", "sessionID": "ses_maker"
    ], workspace: nil))
    let profile = UUID().uuidString
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let old = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 1, updated: 1720, decisionID: nil)
    let current = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 2, updated: 1721, decisionID: nil)
    let draft = OCArtifactComments(item, profile: profile)
    draft.beginReview(old)
    draft.choose(.wholePage("index.html"))
    draft.text = "Use miles"
    draft.add()

    let confirmed = await draft.send(title: "Trail guide · v1", files: [:], review: old, chat: { "ses_maker" }) { _ in
        throw OCMockupReview.NotAdmitted()
    }
    #expect(!confirmed)
    let reopened = OCArtifactComments(item, profile: profile)
    #expect(reopened.pendingReview == nil)
    #expect(reopened.draftReview == old)
    #expect(reopened.notes.map(\.text) == ["Use miles"])
    #expect(reopened.needsVersionConfirmation(current))
    reopened.beginReview(current, movingDraft: true)
    #expect(reopened.draftReview == current)
}
@Test @MainActor func twoReadersShareOneApprovalSendAndAnOldReplyCannotClearTheNext() throws {
    let id = "art_" + UUID().uuidString
    let item = try #require(OCArtifactItem(published: [
        "id": .string(id), "entry": "index.html", "title": "Trail guide", "sessionID": "ses_maker"
    ], workspace: nil))
    let profile = UUID().uuidString
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let target = OCMockupReview.Target(artifact: id, directory: "/fixture", version: 1, updated: 1720, decisionID: nil)
    let first = OCMockupReview.Approval(target: target, session: "ses_maker", choice: "Scenic")
    let next = OCMockupReview.Approval(target: target, session: "ses_maker", choice: "Compact")
    let reader = OCArtifactComments.open(item, profile: profile)
    let reopened = OCArtifactComments.open(item, profile: profile)

    try reader.saveApproval(first)
    #expect(reader.beginApprovalSend(first))
    #expect(!reopened.beginApprovalSend(first))
    try reader.clearApproval(first)
    reader.endApprovalSend()
    try reopened.saveApproval(next)
    try reader.clearApproval(first)
    #expect(reopened.pendingApproval == next)
}

@Test func aQuestionReaderRestoresItsExactReviewPinWithoutChangingOldSavedReaders() throws {
    let item = OCArtifactReturn.Reference.published("art_guide", workspace: nil)
    let pin = OCMockupReview.Target(artifact: "art_guide", directory: "/fixture", version: 1, updated: 1720, decisionID: nil)
    let saved = OCArtifactReturn(item: item, originID: "ses_maker", tab: "chat", task: nil, taskPage: nil,
                                 reviewFromQuestion: pin)
    let bytes = try JSONEncoder().encode(saved)
    #expect(try JSONDecoder().decode(OCArtifactReturn.self, from: bytes).reviewFromQuestion == pin)
    var old = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    old.removeValue(forKey: "reviewFromQuestion")
    let oldBytes = try JSONSerialization.data(withJSONObject: old)
    #expect(try JSONDecoder().decode(OCArtifactReturn.self, from: oldBytes).reviewFromQuestion == nil)
}
@Test func retryingASupersededApprovalConfirmsOnlyItsOriginalReceipt() {
    var compact = second
    compact["status"] = "approved"
    compact["choice"] = "Compact"
    compact["decisionID"] = "msg_compact"
    var output: OCValue = [
        "latestRevision": 2, "revisions": .array([first, compact]),
        "receipt": ["revision": 2, "updated": 1721, "kind": "approve", "choice": "Scenic",
                    "messageID": "msg_scenic", "superseded": true]
    ]
    let target = OCMockupReview.Target(artifact: "art_guide", directory: "/fixture", version: 2, updated: 1721, decisionID: nil)
    let current = OCMockupReview.Index(output, session: "ses_maker")
    #expect(OCMockupReview.confirms(output, stored: current, target: target, choice: "Scenic", feedback: false))
    #expect(!OCMockupReview.confirms(output, stored: current, target: target, choice: "Compact", feedback: false))
    #expect(!OCMockupReview.confirms(output, stored: current, target: target, choice: "Scenic", feedback: true))
    #expect(current.current(updated: 1721)?.choice == "Compact")
    output["receipt"]["updated"] = 1720
    #expect(!OCMockupReview.confirms(output, stored: current, target: target, choice: "Scenic", feedback: false))
}

import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private let heading = OCArtifactPart(kind: .heading, quote: "Costs", path: "index.html", anchor: "h2:0")

@Test func aPartOfAPageIsDescribedInWords() throws {
    let cell = try #require(OCArtifactPart(page: ["kind": "cell", "quote": "1,200", "anchor": "td:4", "row": "Rent",
                                                  "column": "May", "under": "Costs"], path: "index.html"))
    #expect(cell.sentence == "The cell “1,200” in the row “Rent” in the column “May”")
    let slide = try #require(OCArtifactPart(page: ["kind": "paragraph", "quote": "A  long\n story", "anchor": "p:1",
                                                   "under": "Plan", "slide": 2], path: "deck.html"))
    #expect(slide.sentence == "The paragraph “A long story” under “Plan” on slide 3")
    #expect(OCArtifactPart(page: ["kind": "something new", "anchor": "x"], path: "index.html")?.kind == .part)
    #expect(OCArtifactPart(page: ["kind": "cell"], path: "index.html") == nil)
    #expect(OCArtifactPart(kind: .code, quote: String(repeating: "a", count: 500), path: "a.md", anchor: "1").quote.count == 161)
}

@Test func commentsReachTheAgentAsWordsAndComeBackAsAList() throws {
    let sent = OCSentComments(title: "Budget", notes: [
        .init(part: heading, text: "Say what\nit is for"),
        .init(part: .init(kind: .spot, quote: "", place: "25% from the left and 50% from the top",
                          path: "images/plan.png", anchor: "0.25,0.5"), text: "Brighter"),
    ])
    #expect(sent.prompt == """
    My comments on the artifact “Budget”:

    1. The heading “Costs”: Say what
       it is for
    2. The spot in the picture 25% from the left and 50% from the top in plan.png: Brighter
    """)
    // Two pages can both be called index.html.
    #expect(OCSentComments(title: "Budget", notes: [
        .init(part: .init(kind: .heading, quote: "Costs", path: "may/index.html", anchor: "1:h2"), text: "Shorter"),
    ]).prompt.hasSuffix("1. The heading “Costs” in may/index.html: Shorter"))
    let row: OCValue = ["metadata": [OCSentComments.key: sent.metadata]]
    #expect(OCSentComments.read(row, text: sent.prompt) == sent)
    // Metadata that says something else than the message never hides what was sent.
    #expect(OCSentComments.read(row, text: sent.prompt + " And more") == nil)
    #expect(OCSentComments.read(["metadata": ["source": "other"]], text: sent.prompt) == nil)
}

@Test func onlyKnownMessagesFromAPageCount() {
    if case .part(let row) = OCPageMark(["part": ["anchor": "h2:0"]]) { #expect(row["anchor"] == "h2:0") } else { Issue.record("no part") }
    if case .open(let number) = OCPageMark(["open": 2]) { #expect(number == 2) } else { Issue.record("no comment") }
    if case .scroll(let y) = OCPageMark(["scroll": -3.5]) { #expect(y == 0) } else { Issue.record("no place") }
    #expect(OCPageMark("open") == nil)
    #expect(OCPageMark(["other": 1]) == nil)
}

private func pageSpot(_ anchor: String, x: OCValue, position: String) -> OCValue {
    ["kind": "pageSpot", "anchor": .string(anchor), "quote": "Totals", "position": .string(position),
     "under": "Budget", "slide": 1,
     "location": ["x": x, "y": .number(0.4), "pageX": .number(0.7), "pageY": .number(0.2), "identity": "section:Totals"]]
}

@Test func aPageSpotKeepsItsPositionAndSendsPlainWords() throws {
    let part = try #require(OCArtifactPart(page: pageSpot("1/2:section@0.35,0.4", x: .number(0.35),
        position: "inside “Totals”, 35% from the left and 40% from the top"), path: "deck.html"))
    let sent = OCSentComments(title: "Budget", notes: [.init(part: part, text: "More space here")])
    #expect(sent.prompt.hasSuffix("The part inside “Totals”, 35% from the left and 40% from the top under “Budget” on slide 2 in deck.html: More space here"))
    #expect(OCSentComments.read(["metadata": [OCSentComments.key: sent.metadata]], text: sent.prompt) == sent)
    #expect(sent.metadata["notes"].array.first?["part"]["location"]["x"] == .number(0.35))

    // The prerelease page-spot metadata had no prompt-wording field.
    let prior: OCValue = ["title": "Plan", "notes": [[
        "id": "461AABBE-7546-48AD-86E7-CDDEA121E435", "text": "More space here",
        "part": ["kind": "pageSpot", "quote": "Totals", "path": "deck.html",
                 "place": "inside “Totals”", "anchor": "1/2:section@0.35,0.4"]
    ]]]
    let priorPrompt = "My comments on the artifact “Plan”:\n\n1. The spot inside “Totals” in deck.html: More space here"
    #expect(OCSentComments.read(["metadata": [OCSentComments.key: prior]], text: priorPrompt)?.notes.first?.part.kind == .pageSpot)
}

@Test func pageSpotDraftAnchorsAreStableAndReadOlderKeyOrders() throws {
    let spot = OCArtifactPart(kind: .pageSpot, quote: "Totals", path: "deck.html", anchor: "section:2",
                              location: .init(x: 0.25, y: 0.5, pageX: 0.75, pageY: 0.25, identity: "section:Totals",
                                              layout: nil, background: nil))
    func anchor(_ json: String) -> String { "unbound-page-spot:" + Data(json.utf8).base64EncodedString() }
    let legacy = anchor("""
    {"path":"deck.html","kind":"pageSpot","anchor":"section:2","place":"","quote":"Totals","pageSpotUsesPartName":true,\
    "location":{"x":0.25,"y":0.5,"pageX":0.75,"pageY":0.25,"identity":"section:Totals"}}
    """)
    let saved = OCArtifactPart(kind: .part, quote: "", path: "deck.html", anchor: legacy)
    #expect(saved.restoredFromDraft == spot)

    let canonical = anchor("""
    {"anchor":"section:2","kind":"pageSpot",\
    "location":{"identity":"section:Totals","pageX":0.75,"pageY":0.25,"x":0.25,"y":0.5},\
    "pageSpotUsesPartName":true,"path":"deck.html","place":"","quote":"Totals"}
    """)
    let repeated = try (0..<16).map { _ in try spot.forDraft().anchor }
    #expect(Set(repeated) == [canonical])
}

@Test @MainActor func pageSpotDraftsRoundTripThroughTheTonightDecoder() async throws {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    var hit = pageSpot("1/2:section@0.35,0.4", x: .number(0.35),
                       position: "inside “Totals”, 35% from the left and 40% from the top")
    hit["view"] = ["key": "slide:2", "label": "Budget", "witness": "budget"]
    hit["preview"] = "tab:budget"
    hit["location"]["layout"] = "layout-1"
    let spot = try #require(OCArtifactPart(page: hit, path: "deck.html"))
    let bridge = try JSONDecoder().decode(OCValue.self, from: Data(OCPageMarks.json(spot).utf8))
    #expect(bridge["kind"] == "pageSpot" && bridge["anchor"] == "1/2:section@0.35,0.4")
    let draft = OCArtifactComments(item, profile: profile)
    draft.choose(spot)
    draft.text = "More space here"
    draft.add()
    var first: OCArtifactComments.Submission?
    #expect(await !draft.send(title: "Plan", files: [:], chat: { "ses_home" }) {
        first = $0
        throw OCError("Receipt lost")
    })
    draft.choose(heading)
    draft.text = "Unfinished"

    // The released decoder reads the whole file or none of it, including the pending submission.
    let older = try JSONDecoder().decode(TonightArtifactComments.Kept.self, from: Data(contentsOf: file))
    let saved = try #require(older.notes.first)
    let pending = try #require(older.submission)
    #expect(saved.text == "More space here")
    #expect(saved.part.kind == .part)
    #expect(saved.part.path == "deck.html")
    #expect(saved.part.place == "inside “Totals”, 35% from the left and 40% from the top under “Budget” on slide 2")
    #expect(pending.comments.notes == [saved])
    #expect(pending.comments.prompt == first?.comments.prompt)
    #expect(pending.sessionID == "ses_home" && pending.messageID == first?.messageID)
    #expect(older.draft?.text == "Unfinished")

    // The older writer drops unknown keys. Opening the result must keep the pending send and location.
    try JSONEncoder().encode(older).write(to: file)
    let reopened = OCArtifactComments(item, profile: profile)
    #expect(reopened.notes.first?.part == spot)
    #expect(reopened.text == "Unfinished")
    reopened.cancel()
    let retried = await reopened.send(title: "Renamed", files: [:], chat: { "ses_other" }) {
        #expect($0 == first)
    }
    #expect(retried)
}

@Test @MainActor func aTonightDraftPreservesTheEarlierPictureSpotAndPendingSend() async throws {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let imageSpot = TonightArtifactComments.OCArtifactPart(kind: .spot, quote: "", place: "50% from the left",
                                                          path: "plan.png", anchor: "0.5,0.4")
    let note = TonightArtifactComments.OCArtifactNote(part: imageSpot, text: "Brighter")
    let sent = TonightArtifactComments.OCSentComments(title: "Plan", notes: [note], publication: "art_plan")
    let older = TonightArtifactComments.Kept(notes: [note], submission: .init(
        sessionID: "ses_home", messageID: "msg_saved", comments: sent, questions: ["frm_original"]
    ))
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try JSONEncoder().encode(older).write(to: file)

    let reopened = OCArtifactComments(item, profile: profile)
    #expect(reopened.notes.first?.id == note.id)
    #expect(reopened.notes.first?.part.kind == .spot)
    #expect(reopened.notes.first?.part.anchor == "0.5,0.4")
    let retried = await reopened.send(title: "Renamed", files: [:], chat: { throw OCError("Must use the saved chat") }) {
        #expect($0.messageID == "msg_saved" && $0.sessionID == "ses_home")
        #expect($0.questions == ["frm_original"])
        #expect($0.comments.prompt == sent.prompt)
    }
    #expect(retried)
}

@Test @MainActor func twoPageSpotsOnTheSameCardKeepSeparateDrafts() throws {
    let item = note(), comments = OCArtifactComments(item, profile: "test")
    let first = try #require(OCArtifactPart(page: pageSpot("1/2:section@0.35,0.4", x: .number(0.35), position: "inside “Totals”"), path: "index.html"))
    let second = try #require(OCArtifactPart(page: pageSpot("1/2:section@0.7,0.4", x: .number(0.7), position: "inside “Totals”"), path: "index.html"))
    comments.picking = true
    comments.choose(first)
    comments.text = "Left"
    comments.choose(second)
    comments.text = "Right"
    comments.add()
    #expect(comments.notes.map(\.text) == ["Left", "Right"])
    #expect(OCArtifactComments(item, profile: "test").notes == comments.notes)
    comments.take(.open(1), path: "index.html")
    #expect(comments.text == "Left")
    comments.take(.open(2), path: "index.html")
    #expect(comments.text == "Right")
}

@Test func aPageSpotNeedsUsableCoordinates() {
    #expect(OCArtifactPart(page: pageSpot("1/2:section@0.35,0.4", x: .string("NaN"), position: "inside “Totals”"), path: "index.html") == nil)
}

@Test @MainActor func repeatedWordsInSeparateViewsKeepSeparateComments() throws {
    let comments = OCArtifactComments(note(), profile: "test")
    func words(_ n: Int, _ title: String) throws -> OCArtifactPart {
        try #require(OCArtifactPart(page: [
            "kind": "words", "quote": "Before", "anchor": "1/0/2:strong|0|6",
            "view": ["key": .string("number:\(n)"), "label": .string("\(n). \(title)")],
        ], path: "index.html"))
    }
    comments.choose(try words(1, "First view"))
    comments.text = "One"
    comments.choose(try words(2, "Second view"))
    comments.text = "Two"
    comments.add()
    #expect(comments.notes.map(\.text) == ["One", "Two"])
    let sent = OCSentComments(title: "Gallery", notes: comments.notes)
    #expect(sent.prompt.contains("The words “Before” in the view “2. Second view”: Two"))
}

@Test @MainActor func anUnplacedOldCommentIsStillEditable() throws {
    let item = note(), comments = OCArtifactComments(item, profile: "test")
    let old = OCArtifactPart(kind: .drawing, quote: "", place: "under “First view”", path: "index.html", anchor: "1/2:svg")
    comments.choose(old)
    comments.text = "More contrast"
    comments.add()
    let reopened = OCArtifactComments(item, profile: "test")
    let kept = try #require(reopened.notes.first)
    let status = try #require(OCPageMark(["placements": [kept.id.uuidString: "unknownView"]]))
    reopened.take(status, path: "index.html")
    reopened.open(0)
    #expect(reopened.placement(of: kept.part) == .unknownView)
    #expect(reopened.text == "More contrast")
    #expect(reopened.part?.place == "under “First view”")
    #expect(OCSentComments(title: "Gallery", notes: reopened.notes).prompt.hasSuffix("The drawing or chart under “First view”: More contrast"))
}

@Test @MainActor func aPinOpensTheSameCommentAfterItIsRenumbered() throws {
    let comments = OCArtifactComments(note(), profile: "test")
    comments.choose(heading)
    comments.text = "First"
    comments.add()
    comments.choose(.init(kind: .paragraph, quote: "Estimate", path: "index.html", anchor: "1/2:p"))
    comments.text = "Second"
    comments.add()
    let second = try #require(comments.notes.last).id
    let open = try #require(OCPageMark(["openPin": second.uuidString]))
    comments.open(0)
    comments.remove()
    comments.take(open, path: "index.html")
    #expect(comments.editing == second)
    #expect(comments.text == "Second")
}

@Test @MainActor func installedVersionGalleryDraftsKeepTheirTextAndPlace() throws {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    // The installed version stored completed-but-unsent notes and the active editor without the new anchor fields.
    let legacy = Data("""
    {"notes":[{"id":"8E520DD1-6AD8-47F1-B478-5AAEC690ECCC","text":"Keep this caption",
    "part":{"kind":"caption","quote":"Before","path":"index.html","place":"under “1. First idea”","anchor":"1/0/2:figcaption"}}],
    "draft":{"id":"2D65C5FD-431B-4840-A626-C6CE80F7A07D","text":"Unfinished drawing note",
    "part":{"kind":"drawing","quote":"","path":"index.html","place":"under “2. Second idea”","anchor":"1/0/3:svg"}}}
    """.utf8)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try legacy.write(to: file)
    let updated = OCArtifactComments(item, profile: profile)
    #expect(updated.text == "Unfinished drawing note")
    #expect(updated.part?.place == "under “2. Second idea”")
    updated.text = "Edited unfinished note"
    updated.add()
    updated.open(0)
    #expect(updated.text == "Keep this caption")
    #expect(updated.part?.place == "under “1. First idea”")
    updated.text = "Edited caption"
    updated.add()
    let reopened = OCArtifactComments(item, profile: profile)
    #expect(reopened.notes.map(\.text) == ["Edited caption", "Edited unfinished note"])
    #expect(reopened.notes.map(\.part.place) == ["under “1. First idea”", "under “2. Second idea”"])
}

@Test @MainActor func commentsWaitOnTheDeviceUntilTheyAreSent() async {
    let item = OCArtifactItem(location: .init(directory: "/Projects/" + UUID().uuidString, title: "Home"),
                              file: .init(path: "Artifacts/Note.md", isDirectory: false))
    let comments = OCArtifactComments(item, profile: "test")
    comments.picking = true
    comments.choose(heading)
    comments.text = "  \n"
    comments.add()
    #expect(comments.notes.isEmpty)
    comments.text = "Shorter"
    comments.add()
    #expect(comments.part == nil)
    // The same part again opens its comment instead of starting another.
    comments.choose(heading)
    #expect(comments.text == "Shorter")
    comments.text = "Much shorter"
    comments.add()
    #expect(comments.notes.map(\.text) == ["Much shorter"])
    #expect(OCArtifactComments(item, profile: "test").notes == comments.notes)

    // A second try carries the id of the first, so a message that did arrive isn't sent twice.
    var ids: [String] = []
    #expect(await !comments.send(title: "Note", files: [:], chat: { "ses_home" }) {
        ids.append($0.messageID)
        throw OCError("Offline")
    })
    #expect(comments.notes.count == 1)
    #expect(comments.problem != nil)
    #expect(await comments.send(title: "Note", files: [:], chat: { "ses_home" }) { ids.append($0.messageID) })
    #expect(ids.count == 2 && ids[0] == ids[1])
    #expect(comments.notes.isEmpty && !comments.picking)
    #expect(OCArtifactComments(item, profile: "test").notes.isEmpty)
}

private func note() -> OCArtifactItem {
    .init(location: .init(directory: "/Projects/" + UUID().uuidString, title: "Home"),
          file: .init(path: "Artifacts/Note.md", isDirectory: false))
}

@Test(arguments: [false, true])
@MainActor func reopeningCommentsWhileSendingSharesTheDraft(lookingUpChat: Bool) async {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let comments = OCArtifactComments.open(item, profile: profile)
    comments.choose(heading)
    comments.text = "First comment"
    comments.add()

    @MainActor func reopen() async {
        let other = OCArtifactComments.open(item, profile: profile)
        #expect(other.sending)
        other.open(0)
        #expect(other.part == nil)
        #expect(await !other.send(title: "Note", files: [:], chat: { "ses_home" }) { _ in })
    }
    let sent = await comments.send(title: "Note", files: [:], chat: {
        if lookingUpChat { await reopen() }
        return "ses_home"
    }) { _ in
        if !lookingUpChat {
            await reopen()
            throw OCError("Chat is gone", status: 404)
        }
    }
    #expect(sent == lookingUpChat)
    let reopened = OCArtifactComments.open(item, profile: profile)
    #expect(!reopened.sending && reopened.notes.isEmpty == sent)
    #expect(OCArtifactComments(item, profile: profile).notes == reopened.notes)
}

@Test @MainActor func anUnfinishedCommentIsStillThereLater() async {
    let item = note(), comments = OCArtifactComments(item, profile: "test")
    comments.picking = true
    comments.choose(heading)
    comments.text = "Say wh"
    let later = OCArtifactComments(item, profile: "test")
    #expect(later.part == heading && later.text == "Say wh" && later.editing == nil && later.notes.isEmpty)
    later.add()

    // A change to a finished comment is kept as a change, not as another comment.
    later.open(0)
    later.text = "Say why"
    let last = OCArtifactComments(item, profile: "test")
    #expect(last.editing == later.notes[0].id && last.text == "Say why")
    last.add()
    #expect(last.notes.map(\.text) == ["Say why"])

    #expect(await last.send(title: "Note", files: [:], chat: { "ses_home" }) { _ in })
}

@Test(arguments: ArtifactReceiptWire.Refusal.allCases)
@MainActor func commentsKeepTheirReceiptUnlessTheExactChatWasDeleted(refusal: ArtifactReceiptWire.Refusal) async throws {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    let snapshot = file.appendingPathExtension("snapshot")
    defer {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: snapshot)
    }
    let wire = try ArtifactReceiptWire.fixture(refusal)
    defer { wire.close() }
    let draft = OCArtifactComments(item, profile: profile)
    draft.choose(heading)
    draft.text = "Shorter"
    draft.add()
    let path = "index.html"
    let old = [path: "Original"]
    #expect(await !draft.send(title: "Plan", files: old, chat: { wire.sessionID }, wire.send))
    let messageID = try #require(wire.attempts.first)
    let reopened = OCArtifactComments(item, profile: profile)
    #expect(await !reopened.send(title: "Renamed", files: [:], chat: { wire.sessionID }, wire.send))

    let saved = OCArtifactComments(item, profile: profile)
    if refusal == .exactSession {
        let retried = await saved.send(title: "Renamed", files: [:], chat: { "ses_replacement" }) {
            #expect($0.sessionID == "ses_replacement" && $0.messageID != messageID)
        }
        #expect(retried)
    } else {
        #expect(await saved.send(title: "Renamed", files: [:],
                                 chat: { throw OCError("Must reuse the original chat") }, wire.send))
        #expect(wire.attempts == [messageID, messageID, messageID])
        #expect(saved.before(path, now: "Later") == "Original")
    }
    #expect(saved.notes.isEmpty)
}

@Test @MainActor func retryingCommentsKeepsTheOriginalChatPromptAndFiles() async throws {
    let item = note(), comments = OCArtifactComments(item, profile: "test")
    let path = "index.html", old = "<h2>Costs</h2>", new = "<h2>Budget</h2><h2>Costs</h2>"
    comments.choose(heading)
    comments.text = "Shorter"
    comments.add()

    var attempts: [OCArtifactComments.Submission] = []
    #expect(await !comments.send(title: "Plan", files: [path: old], chat: { "ses_home" }) {
        attempts.append($0)
        throw OCError("Offline")
    })

    let reopened = OCArtifactComments(item, profile: "test")
    #expect(reopened.before(path, now: new) == nil)
    reopened.settle(path, parts: [heading.moved(to: "h2:1")])
    #expect(reopened.notes.first?.part.anchor == "h2:1")
    #expect(await reopened.send(title: "New plan", files: [path: new], chat: { "ses_other" }) { attempts.append($0) })
    let first = try #require(attempts.first)
    #expect(first.sessionID == "ses_home" && first.comments.title == "Plan")
    #expect(attempts == [first, first])
    let later = OCArtifactComments(item, profile: "test")
    #expect(later.before(path, now: new) == old)
}

@Test(arguments: [false, true])
@MainActor func anOlderPendingCommentStillRetries(hasFiles: Bool) async throws {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    let sent = OCSentComments(title: "Plan", notes: [.init(part: heading, text: "Shorter")])
    var pending: OCValue = ["sessionID": "ses_home", "messageID": "msg_old", "comments": sent.metadata]
    if hasFiles { pending["files"] = ["index.html": "Old"] }
    let payload: OCValue = ["notes": sent.metadata["notes"], "submission": pending]
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: file.appendingPathExtension("snapshot"))
    }
    try JSONEncoder().encode(payload).write(to: file)

    let comments = OCArtifactComments(item, profile: profile)
    #expect(comments.notes == sent.notes)
    var delivered: OCArtifactComments.Submission?
    #expect(await comments.send(title: "New plan", files: ["index.html": "New"], chat: { "ses_other" }) { delivered = $0 })
    let submission = try #require(delivered)
    #expect(submission.sessionID == "ses_home" && submission.messageID == "msg_old" && submission.comments == sent)
    #expect(submission.questions == nil && submission.files == nil)
    #expect(comments.before("index.html", now: "Later") == (hasFiles ? "Old" : nil))
}

@Test @MainActor func typingKeepsTheDraftWithoutRewritingThePendingArtifact() async throws {
    let item = note(), profile = "test"
    let file = OCDraftFile.path(profile: profile, id: "artifact-comments:" + item.pinID)
    let snapshot = file.appendingPathExtension("snapshot")
    defer {
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: snapshot)
    }
    let comments = OCArtifactComments(item, profile: profile)
    comments.choose(heading)
    comments.text = "Shorter"
    comments.add()
    let old = String(repeating: "<h2>Costs</h2>", count: 4_000)
    let sent = await comments.send(title: "Note", files: ["index.html": old], chat: { "ses_home" }) { _ in throw OCError("Offline") }
    #expect(!sent)
    comments.open(0)
    let attributes = try FileManager.default.attributesOfItem(atPath: snapshot.path)
    let inode = try #require(attributes[.systemFileNumber] as? NSNumber)
    comments.text = "New wording"
    #expect(try Data(contentsOf: file).count < 4_096)
    let edited = try FileManager.default.attributesOfItem(atPath: snapshot.path)
    #expect((edited[.systemFileNumber] as? NSNumber) == inode)
    #expect(OCArtifactComments(item, profile: profile).text == "New wording")
}

@Test @MainActor func wordsStayWithThePartTheyWereWrittenAbout() {
    let comments = OCArtifactComments(note(), profile: "test")
    let other = OCArtifactPart(kind: .paragraph, quote: "Rent goes up", path: "index.html", anchor: "p:1")
    comments.picking = true
    comments.choose(heading)
    comments.text = "Shorter"
    comments.choose(other)
    #expect(comments.notes == [.init(id: comments.notes[0].id, part: heading, text: "Shorter")])
    #expect(comments.part == other && comments.text.isEmpty)
    comments.text = "Why?"
    // Leaving the choosing doesn't throw away what was written.
    comments.picking = false
    #expect(comments.part == other && comments.text == "Why?")
    comments.cancel()

    // Moving the ends of a selection is still the same comment.
    func words(_ quote: String, _ from: Int, _ to: Int) -> OCArtifactPart {
        .init(kind: .words, quote: quote, path: "index.html", anchor: "1/2:p|\(from)|\(to)")
    }
    comments.choose(words("goes", 5, 9))
    comments.text = "Rises"
    comments.choose(words("goes up", 5, 12))
    #expect(comments.notes.count == 1 && comments.text == "Rises" && comments.part?.quote == "goes up")
    comments.choose(words("Rent", 0, 4))
    #expect(comments.notes.count == 2 && comments.text.isEmpty)
}

@Test @MainActor func aCommentFollowsItsWordsInADocument() {
    func parts(_ text: String) -> [OCArtifactPart] { OCMarkdownPage(text: text, title: "Note", path: "note.md").parts }
    let before = parts("# Plan\n\nWe start in May with the garden.\n\nThen the roof.")
    #expect(before.map(\.quote) == ["Plan", "We start in May with the garden.", "Then the roof."])
    let comments = OCArtifactComments(note(), profile: "test")
    comments.choose(before[2])
    comments.text = "When?"
    comments.add()
    comments.choose(before[1])
    comments.text = "June"
    comments.add()

    let after = parts("# Plan\n\nA new start.\n\nWe start in June with the garden.\n\nThen the roof.")
    comments.settle("note.md", parts: after)
    // The roof moved down and keeps its comment. Nothing else takes it over.
    #expect(after.map { comments.number($0) } == [nil, nil, nil, 1])

    // A paragraph that was only reworded in its place keeps the comment too.
    comments.settle("note.md", parts: before)
    #expect(parts("# Plan\n\nWe start in June with the garden.\n\nThen the roof.").map { comments.number($0) } == [nil, 2, 1])
}

@Test @MainActor func whatChangedShowsOnce() {
    let item = OCArtifactItem(location: .init(directory: "/Projects/" + UUID().uuidString, title: "Home"),
                              file: .init(path: "Artifacts/Note.md", isDirectory: false))
    OCArtifactComments(item, profile: "test").remember(["index.html": "old"])
    let later = OCArtifactComments(item, profile: "test")
    #expect(later.before("index.html", now: "old") == nil)
    #expect(later.before("index.html", now: "new") == "old")
    #expect(later.before("index.html", now: "new") == nil)
}

@Test @MainActor func renamingKeepsEveryFileAndDeletingTwiceIsFine() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [EditProtocol.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://edit-fixture.invalid")), token: "fixture-only",
                        transport: URLSession(configuration: config))
    let library = OCArtifactLibrary(api: api)
    let item = try #require(OCArtifactItem(published: EditProtocol.info, workspace: nil))
    try await library.rename(item, to: "New name")
    let body = try JSONDecoder().decode(OCValue.self, from: #require(EditProtocol.patch.withLock { $0 }))
    #expect(body["title"] == "New name")
    #expect(body["entry"] == "index.html")
    // OpenCode leaves a large file out of its answer, and a rename without it would lose it.
    #expect(body["files"] == ["index.html": "<h1>Hi</h1>", "large.css": "body { color: red }"])
    #expect(item.named("New name").pinID == item.pinID)
    try await library.delete(item)
}

private final class EditProtocol: URLProtocol {
    static let patch = Mutex<Data?>(nil)
    struct Comments: Sendable {
        var offline = true
        var receipt: OCValue?
        var attempts: [OCValue] = []
        var closed: [String] = []
    }
    static let comments = Mutex(Comments())
    static let info: OCValue = ["id": "art_edit", "title": "Old name", "provider": "local", "entry": "index.html",
                                "url": "/api/experimental/artifacts/art_edit/view/"]

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "edit-fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var status = 200, data = Data()
        if url.path == "/api/session/ses_home/form", Self.comments.withLock({ $0.offline }) {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        } else if url.path.hasPrefix("/api/session/ses_home/") {
            let reply = commentResponse(url)
            status = reply.status
            data = (try? JSONEncoder().encode(reply.body)) ?? Data()
        } else if request.httpMethod == "PATCH" {
            Self.patch.withLock { $0 = body() }
            data = (try? JSONEncoder().encode(["data": Self.info] as OCValue)) ?? Data()
        } else if request.httpMethod == "DELETE" {
            status = 404
            data = Data(#"{"_tag":"ArtifactNotFoundError","artifactID":"art_edit"}"#.utf8)
        } else if url.path.hasSuffix("large.css") {
            data = Data("body { color: red }".utf8)
        } else if url.lastPathComponent == "artifacts" {
            data = (try? JSONEncoder().encode(["data": []] as OCValue)) ?? Data()
        } else {
            data = (try? JSONEncoder().encode(["data": ["info": Self.info, "files": ["index.html": "<h1>Hi</h1>"],
                                                        "omitted": ["large.css": 70_000]],
                                               "location": ["directory": "/Projects/home"]] as OCValue)) ?? Data()
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func commentResponse(_ url: URL) -> (status: Int, body: OCValue) {
        switch request.httpMethod {
        case "GET" where url.lastPathComponent == "form":
            let ids = Self.comments.withLock { $0.receipt == nil ? ["frm_before"] : ["frm_after"] }
            let forms: [OCValue] = ids.map { ["id": .string($0), "metadata": ["kind": "question", "tool": ["id": "call_1"]]] }
            return (200, ["data": .array(forms)])
        case "POST" where url.lastPathComponent == "prompt":
            guard let body = body(), let prompt = try? JSONDecoder().decode(OCValue.self, from: body) else { return (400, .null) }
            return Self.comments.withLock { state in
                state.attempts.append(prompt["id"])
                if let receipt = state.receipt { return (200, receipt) }
                state.receipt = ["data": ["id": prompt["id"], "sessionID": "ses_home", "type": "user",
                                          "payload": ["text": prompt["text"]]]]
                return (503, .null)
            }
        case "DELETE":
            Self.comments.withLock { $0.closed.append(url.lastPathComponent) }
            return (204, .null)
        default: return (404, .null)
        }
    }

    private func body() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

@Test @MainActor func retryingSavedCommentsLeavesTheQuestionTheyCausedOpen() async throws {
    EditProtocol.comments.withLock { $0 = .init() }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [EditProtocol.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://edit-fixture.invalid")), token: "fixture-only",
                        transport: URLSession(configuration: config))
    let workspace = OCWorkspace(api: api, profile: "test")
    let item = note(), comments = OCArtifactComments(item, profile: workspace.profile)
    comments.choose(heading)
    comments.text = "Shorter"
    comments.add()
    let actions = OCArtifactActions(workspace: workspace, item: item, arrive: {})
    let file = OCDraftFile.path(profile: workspace.profile, id: "artifact-comments:" + item.pinID)
    defer { try? FileManager.default.removeItem(at: file) }
    let offline = await comments.send(title: "Note", files: [:], questions: actions.questions, chat: { "ses_home" }) { _ in
        Issue.record("Tried to send while offline")
    }
    #expect(!offline)
    EditProtocol.comments.withLock { $0.offline = false }
    let online = OCArtifactComments(item, profile: workspace.profile)
    let sent = await online.send(title: "Note", files: [:], questions: actions.questions, chat: { "ses_other" }) {
        let saved = try JSONDecoder().decode(OCValue.self, from: Data(contentsOf: file))
        #expect(saved["submission"]["questions"] == ["frm_before"])
        try await workspace.sendComments($0)
    }
    #expect(!sent)
    #expect(EditProtocol.comments.withLock { $0.attempts.count == 1 && $0.closed.isEmpty })

    let reopened = OCArtifactComments(item, profile: workspace.profile)
    let retried = await reopened.send(title: "Note", files: [:], questions: actions.questions,
                                      chat: { throw OCError("Must reuse the chat") }) { try await workspace.sendComments($0) }
    #expect(retried)
    let result = EditProtocol.comments.withLock { $0 }
    #expect(result.attempts.count == 2 && result.attempts.first == result.attempts.last)
    #expect(result.closed == ["frm_before"])
}

@Test func aSharedCopyDoesNotStayBehind() async throws {
    let files = FileManager.default
    let place = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: place, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: place) }
    let file = place.appending(component: "plan.html")
    try Data("Plan".utf8).write(to: file)
    let copy = try OCSharedCopy.make(of: file, named: "plan.html", in: place, lasting: .milliseconds(200))
    #expect(try Data(contentsOf: copy) == Data("Plan".utf8))
    for _ in 0..<50 where files.fileExists(atPath: copy.path) { try await Task.sleep(for: .milliseconds(100)) }
    #expect(!files.fileExists(atPath: copy.deletingLastPathComponent().path))

    let old = try OCSharedCopy.make(of: file, named: "plan.html", in: place)
    OCSharedCopy.clear(place, before: .now.addingTimeInterval(-3_600))
    #expect(files.fileExists(atPath: old.path))
    OCSharedCopy.clear(place, before: .now.addingTimeInterval(1))
    #expect(!files.fileExists(atPath: old.path))
    #expect(files.fileExists(atPath: file.path))
}

@Test func publishedCommentPromptIdentifiesTheArtifactWhileOlderMetadataStillReads() throws {
    let part = OCArtifactPart(kind: .heading, quote: "Totals", path: "index.html", anchor: "a")
    let notes = [OCArtifactNote(part: part, text: "Check these figures.")]
    let first = OCSentComments(title: "Budget", notes: notes, publication: "art_first")
    let second = OCSentComments(title: "Budget", notes: notes, publication: "art_second")
    #expect(first.prompt.contains("(art_first)"))
    #expect(first.prompt != second.prompt)
    #expect(OCSentComments.read(["metadata": [OCSentComments.key: first.metadata]], text: first.prompt) == first)
    let old = OCSentComments(title: "Budget", notes: notes)
    #expect(old.metadata["publication"] == .null)
    #expect(OCSentComments.read(["metadata": [OCSentComments.key: old.metadata]], text: old.prompt) == old)
}

@Test @MainActor func previewFactoryKeepsPublishedIdentityAndOriginalDestinationAcrossDraftAndRetry() async throws {
    func item(_ id: String) throws -> OCArtifactItem {
        try #require(OCArtifactItem(published: ["id": .string(id), "title": "Same title", "entry": "index.html"], workspace: nil))
    }
    let first = try item("art_first"), second = try item("art_second")
    let profile = "factory-test-" + UUID().uuidString
    let firstFile = OCDraftFile.path(profile: profile, id: "artifact-comments:" + first.pinID)
    let secondFile = OCDraftFile.path(profile: profile, id: "artifact-comments:" + second.pinID)
    defer {
        for file in [firstFile, secondFile] {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("snapshot"))
        }
    }
    var firstPreview: OCArtifactComments? = .open(first, profile: profile)
    firstPreview?.choose(heading)
    firstPreview?.text = "One draft"
    firstPreview = nil
    var reopened: OCArtifactComments? = .open(first, profile: profile)
    #expect(reopened?.text == "One draft")
    reopened?.add()
    var attempts: [OCArtifactComments.Submission] = []
    do {
        let preview = try #require(reopened)
        #expect(await !preview.send(title: first.title, files: [:], chat: { "ses_first" }) {
            attempts.append($0)
            throw OCError("Offline")
        })
    }
    reopened = nil
    let retry = OCArtifactComments.open(first, profile: profile)
    let sameTitle = OCArtifactComments.open(second, profile: profile)
    #expect(retry.notes.map(\.text) == ["One draft"])
    #expect(sameTitle.notes.isEmpty)
    #expect(await retry.send(title: first.title, files: [:], chat: { "ses_other" }) { attempts.append($0) })
    sameTitle.choose(heading)
    sameTitle.text = "Other artifact"
    sameTitle.add()
    #expect(await sameTitle.send(title: second.title, files: [:], chat: { "ses_second" }) { attempts.append($0) })
    #expect(attempts.map(\.sessionID) == ["ses_first", "ses_first", "ses_second"])
    #expect(attempts.map(\.comments.publication) == ["art_first", "art_first", "art_second"])
    #expect(attempts.first == attempts.dropFirst().first)
}

/// Codable declarations from a4a012334:OCArtifactComments.swift, namespaced for the compatibility test.
/// Stored fields (including the original closed enum) are copied verbatim; no permissive decoder.
private enum TonightArtifactComments {
    struct OCArtifactPart: Codable, Hashable, Sendable {
        enum Kind: String, Codable, Sendable {
            case heading, paragraph, item, term, detail, cell, quote, code, caption, picture, video, drawing, button, control
            case words, spot, part

            /// How the message to the agent names it.
            var name: String {
                switch self {
                case .item: "list item"
                case .drawing: "drawing or chart"
                case .control: "control"
                case .words: "words"
                case .spot: "spot in the picture"
                default: rawValue
                }
            }
        }

        let kind: Kind
        let quote: String
        let place: String
        let path: String
        let anchor: String

        var sentence: String {
            ["The " + kind.name, quote.isEmpty ? nil : "“\(quote)”", place.isEmpty ? nil : place]
                .compactMap { $0 }.joined(separator: " ")
        }
    }

    struct OCArtifactNote: Codable, Hashable, Identifiable, Sendable {
        var id = UUID()
        var part: OCArtifactPart
        var text: String
    }

    struct OCSentComments: Codable, Equatable, Sendable {
        let title: String
        let notes: [OCArtifactNote]
        let publication: String?

        var prompt: String {
            let lines = notes.enumerated().map { index, note in
                let name = (note.part.path as NSString).lastPathComponent
                // Most artifacts are one index.html. In a folder it is another page than that one.
                let file = note.part.path == "index.html" ? "" : " in \(name == "index.html" ? note.part.path : name)"
                return "\(index + 1). \(note.part.sentence)\(file): "
                    + note.text.replacingOccurrences(of: "\n", with: "\n   ")
            }
            let identity = publication.map { " (\($0))" } ?? ""
            return "My comments on the artifact “\(title)”\(identity):\n\n" + lines.joined(separator: "\n")
        }
    }

    struct Kept: Codable {
        var notes: [OCArtifactNote]
        var draft: OCArtifactNote?
        var submission: Submission?
    }

    struct Submission: Codable, Equatable, Sendable {
        let sessionID: String
        let messageID: String
        let comments: OCSentComments
        var files: [String: String]?
        var questions: [String]?
        var awaitingQuestions: Bool?
    }
}

import Foundation
import Testing
@testable import OpenCodeKit

struct OCDecisionCardTests {
    @MainActor @Test func anotherSelectionCannotReleaseTheCardOwnersLock() {
        let selection = OCDecisionSelection(), first = UUID(), second = UUID()
        #expect(selection.open(first))
        #expect(!selection.open(second))
        selection.close(second)
        #expect(selection.isActive)
        selection.close(first)
        #expect(!selection.isActive)
        #expect(selection.open(second))
    }

    @MainActor @Test func choiceNameLeavesAnIndependentLinkForVoiceOver() {
        #expect(OCDecisionText.choiceLabel("Reviewed", detail: "[Fixture instructions](https://example.invalid)") == "Reviewed")
        #expect(OCDecisionText.choiceLabel("Always allow", detail: "[prod](target)", verbatimDetail: true)
                == "Always allow, [prod](target)")
        #expect(OCDecisionText.choiceLabel("Reviewed", detail: "[Details](/api/experimental/artifacts/art_example/view/)",
                                          artifacts: true) == "Reviewed")
    }

    private let questions: OCValue = [
        ["header": "Color", "question": "Which color should the cover have?", "options": [
            ["label": "Blue (Recommended)", "description": "The cover matches the other books.\nWhy: It’s easy to read.\nPreview: covers/blue.png"],
            ["label": "Green", "description": "The cover stands out."],
        ]],
        ["header": "Days", "question": "On which days should it go out?", "multiple": true,
         "options": [["label": "Monday", "description": ""], ["label": "Friday", "description": ""]]],
        ["header": "Title", "question": "What should it be called?", "options": []],
    ]

    private func part(_ state: OCValue, id: String = "call_1") -> OCMessagePart {
        OCMessagePart(id: "part", raw: ["type": "tool", "id": .string(id), "name": "question", "state": state])
    }

    private func form() throws -> OCFormData {
        try #require(OCSentDecisions(part(["status": "completed", "input": ["questions": questions], "metadata": ["answers": [[], [], []]]]))).form
    }

    @Test func aChoiceSaysWhatItLeadsToAndWhyItIsRecommended() throws {
        let blue = try #require(form().fields[0].options.first)
        #expect(blue.label == "Blue" && blue.value == "Blue (Recommended)" && blue.isRecommended)
        #expect(blue.description == "The cover matches the other books.")
        #expect(blue.reason == "It’s easy to read.")
        #expect(blue.preview == "covers/blue.png")
        let plain = OCFormOption(id: "0", value: "a", label: "(Recommended)", description: "Why: because\nand more")
        #expect(plain.label == "(Recommended)" && !plain.isRecommended)
        #expect(plain.reason == nil && plain.description == "Why: because\nand more", "Only a line at the end is the reason.")
    }

    @Test func aPictureIsAFileInTheProjectOrAnArtifact() {
        #expect(OCDecisionPictures.source("https://example.com/x/art_abc123", directory: "/work") == .artifact("art_abc123"))
        #expect(OCDecisionPictures.source("art_abc123", directory: "/work") == .artifact("art_abc123"))
        #expect(OCDecisionPictures.source("/api/experimental/artifacts/art_abc123/view/", directory: "/work") == .artifact("art_abc123"))
        #expect(OCDecisionPictures.source("https://example.com/api/experimental/artifacts/art_abc123/view/art_nested",
                                          directory: "/work") == .artifact("art_abc123"))
        #expect(OCDecisionPictures.source("[The mockup](/api/experimental/artifacts/art_abc123/view/)",
                                          directory: "/work") == .artifact("art_abc123"))
        #expect(OCDecisionPictures.source("covers/art_blue.png", directory: "/work") == .file("covers/art_blue.png"))
        #expect(OCDecisionPictures.source("/etc/passwd", directory: "/work") == nil)
    }

    @Test func aChoiceKeepsItsPreviewBesideChoicesWithoutPictures() throws {
        let field = try form().fields[0]
        #expect(field.pictureChoices == Set([field.options[0].id]))
    }

    private func previewOptions(_ references: [String?]) -> [OCFormOption] {
        references.enumerated().map { index, reference in
            OCFormOption(id: "option-\(index)", value: "\(index)", label: "Option \(index)",
                         description: reference.map { "Preview: \($0)" })
        }
    }

    @Test func aSharedPreviewIsOnePictureAndNormalRows() {
        let artifact = OCDecisionPictures.Source.artifact("art_mockup")
        for references in [
            ["art_mockup", "/api/experimental/artifacts/art_mockup/view/",
             "https://example.invalid/api/experimental/artifacts/art_mockup/view/"],
            ["art_mockup", nil, "[Mockup](/api/experimental/artifacts/art_mockup/view/)"],
        ] {
            let previews = OCDecisionPreviewSet(options: previewOptions(references), directory: "/work")
            #expect(previews.sources == [artifact])
            #expect(previews.shown(selected: ["1"], loaded: [artifact]) == .init(source: artifact, label: nil))
            #expect(previews.shown(selected: [], loaded: []) == nil)
        }
        let file = OCDecisionPictures.Source.file("covers/My Mockup.png")
        let previews = OCDecisionPreviewSet(options: previewOptions(["covers/My Mockup.png", "[Mockup](covers/My%20Mockup.png)"]),
                                            directory: "/work")
        #expect(previews.sources == [file])
        #expect(previews.shown(selected: [], loaded: [file]) == .init(source: file, label: nil))
    }

    @Test func aDistinctPreviewFollowsTheChoiceButCanBeBrowsedIndependently() {
        let front = OCDecisionPictures.Source.file("front.png"), back = OCDecisionPictures.Source.file("back.png")
        let options = [
            OCFormOption(id: "front", value: "front", label: "Front", description: "Preview: ./front.png"),
            OCFormOption(id: "back", value: "back", label: "Back (Recommended)", description: "Preview: /work/back.png"),
            OCFormOption(id: "same", value: "same", label: "Same front", description: "Preview: front.png"),
            OCFormOption(id: "none", value: "none", label: "No picture", description: nil),
        ]
        let previews = OCDecisionPreviewSet(options: options, directory: "/work")
        let loaded: Set = [front, back]
        #expect(previews.browseable(loaded: loaded).map(\.source) == [front, back])
        #expect(previews.shown(selected: [], loaded: loaded) == .init(source: back, label: "Back"))
        #expect(previews.shown(selected: ["same"], loaded: loaded) == .init(source: front, label: "Same front"))
        #expect(previews.shown(selected: ["front", "back"], picked: "front", loaded: loaded)?.source == front)
        #expect(previews.shown(selected: ["back"], browsed: front, loaded: loaded) == .init(source: front, label: "Front"))
        #expect(previews.shown(selected: ["none"], loaded: loaded)?.source == back)
        #expect(previews.shown(selected: ["back"], loaded: [front]) == .init(source: back, label: "Back"))
        #expect(previews.browseable(loaded: [front]).map(\.source) == [front])
        #expect(previews.shown(selected: [], loaded: [front])?.source == front)
        #expect(previews.shown(selected: [], loaded: []) == nil)
    }

    @Test func theServicesQuestionStaysAboveItsFields() throws {
        let request: OCValue = [
            "sessionID": "global", "title": "A service is requesting input",
            "metadata": ["kind": "mcp-elicitation", "server": "drive", "message": "Where should the report go?"],
            "fields": [["key": "drive", "type": "string"], ["key": "folder", "type": "string"]],
        ]
        let shown = OCServiceQuestion.pick(from: [request], calls: ["drive_share"], helping: false, directory: "/work")
        let form = OCFormData(raw: try #require(shown.first))
        #expect(form.heading(above: nil) == "Where should the report go?")
        #expect(form.heading(above: form.summary) == nil)
        #expect(form.headline(for: form.fields[1]) == "folder")
    }

    @Test func theQuestionIsTheTitle() throws {
        let form = try form()
        #expect(form.isAgentQuestion && form.summary == "3 decisions")
        #expect(form.headline(for: form.fields[0]) == "Which color should the cover have?")
        #expect(form.notes(for: form.fields[0]).isEmpty)
        let other = OCFormData(raw: ["title": "Pick the date", "fields": [["key": "day", "type": "string", "title": "Day", "description": "Any day works."]]])
        #expect(other.summary == "Pick the date" && other.headline(for: other.fields[0]) == "Pick the date")
        #expect(other.notes(for: other.fields[0]) == ["Day", "Any day works."])
    }

    @Test func anOwnAnswerJoinsTheChosenOnes() throws {
        let form = try form()
        var answers = OCFormAnswers(form: form)
        answers.multi["q1"] = ["Friday"]
        answers.multiDraft["q1"] = " Sunday "
        #expect(form.evaluate(answers).answers["q1"] == ["Friday"], "Words left behind after going back don’t count.")
        answers.usingCustom.insert("q1")
        #expect(form.evaluate(answers).answers["q1"] == ["Friday", "Sunday"])
    }

    @Test func theLineComesFromTheConversation() throws {
        let sent = try #require(OCSentDecisions(part([
            "status": "completed", "input": ["questions": questions], "metadata": ["answers": [["Blue (Recommended)"], ["Monday", "Friday"], []]],
        ])))
        let fields = sent.questions(in: sent.form)
        let shown = fields.map { $0.displayAnswer(sent.answers[$0.key]) }
        #expect(shown == ["Blue", "Monday, Friday", nil])
        #expect(OCSentDecisionsRow.words(shown) == "2 decisions sent")
        #expect(OCSentDecisionsRow.words(["Blue"]) == "Blue" && OCSentDecisionsRow.words([nil]) == "Skipped")
        #expect(sent.single(fields[1]).fields.map(\.key) == ["q1"])

        let input: OCValue = ["questions": questions]
        #expect(OCSentDecisions(part(["status": "error", "input": input, "error": ["message": .string(OCSessionClient.skippedQuestion)]]))?.answers == [:])
        #expect(OCSentDecisions(part(["status": "error", "input": input, "error": ["message": .string(OCSessionClient.wroteInstead)]])) == nil)
        #expect(OCSentDecisions(part(["status": "running", "input": input])) == nil)
    }

    @Test func aLineStaysWithItsMessageAndShowsOnce() throws {
        let state: OCValue = ["status": "completed", "input": ["questions": questions], "metadata": ["answers": [["Green"], [], []]]]
        let asked = try OCMessage(raw: ["id": "asked", "type": "assistant", "content": [part(state).raw]])
        let ask = try OCMessage(raw: ["id": "ask", "type": "user", "text": "Go on"])
        let own = try #require(OCSentDecisions(part(state))), tasks = try #require(OCSentDecisions(part(state, id: "call_2")))
        let local = [OCPlacedDecisions(decisions: own, sessionID: "chat", place: "chat", after: "ask", task: nil),
                     OCPlacedDecisions(decisions: tasks, sessionID: "worker", place: "chat", after: "asked", task: "Draw covers"),
                     OCPlacedDecisions(decisions: tasks, sessionID: "other", place: "other", after: "ask", task: nil)]
        let placed = OCPlacedDecisions.placed(local, chat: "chat", rows: [ask, asked], shown: ["ask"])
        #expect(placed.keys.count == 1 && placed["ask"]?.map(\.id) == ["call_1", "call_2"])
        #expect(placed["ask"]?.map(\.sessionID) == ["chat", "worker"])
        #expect(OCPlacedDecisions.placed(local, chat: "chat", rows: [ask], shown: ["ask"])["ask"]?.map(\.id) == ["call_1"])
    }

    @Test func aWorkerCanReuseTheParentsCallIDAndKeepItsOwnPictures() throws {
        let call = part(["status": "completed", "input": ["questions": questions]])
        let asked = try OCMessage(raw: ["id": "asked", "type": "assistant", "content": [call.raw]])
        let sent = try #require(OCSentDecisions(call))
        let worker = OCPlacedDecisions(decisions: sent, sessionID: "worker", place: "chat",
                                       after: "asked", task: "Draw covers", folder: "/worker")
        let placed = OCPlacedDecisions.placed([worker], chat: "chat", rows: [asked], shown: ["asked"])
        let lines = try #require(placed["asked"])
        #expect(Set(lines.map(\.rowKey)).count == 2)
        #expect(lines.map { $0.pictureFolder(in: "/parent") } == ["/parent", "/worker"])
    }

    @Test func aReopenedCardShowsTheLatestNativeChangeForEachField() throws {
        let state: OCValue = ["status": "completed", "input": ["questions": questions], "metadata": ["answers": [["Green"], ["Monday"], ["Cover"]]]]
        let asked = try OCMessage(raw: ["id": "asked", "type": "assistant", "content": [part(state).raw]])
        func metadata(_ field: String, _ value: OCValue, owner: Bool = true) -> OCValue {
            ["unbound.owner": .bool(owner), "unbound.decisionChange": ["question": "call_1", "field": .string(field), "value": value]]
        }
        let first = try OCMessage(raw: ["id": "msg_first", "type": "user", "metadata": metadata("q0", "Blue (Recommended)")])
        let latest = try OCMessage(raw: ["id": "msg_latest", "type": "user", "metadata": metadata("q0", "Red")])
        let unrelated = try OCMessage(raw: ["id": "msg_other", "type": "user", "metadata": metadata("q0", "Yellow", owner: false)])
        let queued = try #require(OCQueuedPrompt(raw: ["id": "msg_queued", "type": "user",
                                                      "payload": ["metadata": metadata("q1", ["Friday", "Sunday"])]]))
        let placed = OCPlacedDecisions.placed([], chat: "chat", rows: [asked, first, latest, unrelated], shown: ["asked"], inbox: [queued])
        let line = try #require(placed["asked"]?.first)
        #expect(line.answer("q0") == "Red")
        #expect(line.answer("q1") == ["Friday", "Sunday"])
        #expect(line.answer("q2") == "Cover")
    }

    @MainActor @Test func editingFromReviewVisitsANewlyRevealedQuestionFirst() throws {
        let form = OCFormData(raw: ["fields": [
            ["key": "mode", "type": "string", "title": "Mode", "options": [["value": "custom", "label": "Custom"]]],
            ["key": "detail", "type": "string", "title": "Detail", "when": [["key": "mode", "op": "eq", "value": "custom"]]]
        ]])
        var answers = OCFormAnswers(form: form)
        answers.strings["mode"] = "custom"
        let active = form.questions(in: form.evaluate(answers))
        #expect(active.map(\.key) == ["mode", "detail"])
        #expect(OCDecisionPager.revealedPage(active: active, known: ["mode"]) == 1)
        #expect(OCDecisionPager.revealedPage(active: active, known: ["mode"], answered: ["detail"]) == nil)
        #expect(OCDecisionPager.revealedPage(active: active, known: ["mode", "detail"]) == nil)
    }

    @Test func aLaterAnswerNamesItsQuestion() {
        #expect(OCSentDecisions.message("Which color?", answer: "Green", changes: true, task: nil)
            == "I’m changing my answer to “Which color?”. It’s now: Green")
        #expect(OCSentDecisions.message("Which color?", answer: "Green", changes: false, task: "Draw covers")
            == "My answer to “Which color?” for the task “Draw covers”: Green")
    }
}

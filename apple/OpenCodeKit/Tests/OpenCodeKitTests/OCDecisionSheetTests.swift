import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor
@Suite(.serialized)
struct OCDecisionSheetTests {
    @Test func cancellationRequiresLoadedPendingQuestionAndValidTarget() throws {
        let api = try makeAPI()
        let target = OCDecisionTarget(api: api, sessionID: "ses_fixture", item: [
            "id": "form_fixture", "sessionID": "ses_fixture",
        ])
        #expect(target.isValid)
        #expect(OCFormReadiness.ready.allowsChange(status: "pending", targetIsValid: true, isBusy: false))
        for readiness in [OCFormReadiness.waiting, .loading, .unavailable] {
            #expect(!readiness.allowsChange(status: "pending", targetIsValid: true, isBusy: false))
        }
        for status in ["answered", "cancelled", "unknown"] {
            #expect(!OCFormReadiness.ready.allowsChange(status: status, targetIsValid: true, isBusy: false))
        }
        #expect(!OCFormReadiness.ready.allowsChange(status: "pending", targetIsValid: true, isBusy: true))
        #expect(!OCFormReadiness.ready.allowsChange(status: "pending", targetIsValid: false, isBusy: false))
    }

    @Test func changedSessionServerOrRequestIsADifferentTarget() throws {
        let api = try makeAPI()
        let row: OCValue = ["id": "per_fixture", "sessionID": "ses_fixture"]
        let original = OCDecisionTarget(api: api, sessionID: "ses_fixture", item: row)
        #expect(original == OCDecisionTarget(api: api, sessionID: "", item: row))
        #expect(original != OCDecisionTarget(api: api, sessionID: "ses_fixture", item: ["id": "per_next"]))
        #expect(original != OCDecisionTarget(api: try makeAPI(), sessionID: "ses_fixture", item: row))
        #expect(!OCDecisionTarget(api: api, sessionID: "ses_other", item: row).isValid)
        #expect(!OCDecisionTarget(api: api, sessionID: "ses_fixture", item: ["id": " "]).isValid)
        #expect(!OCDecisionTarget(api: api, sessionID: "", item: ["id": "per_fixture"]).isValid)
    }

    @Test func sendingIncludesTheOwnAnswer() {
        let form = OCFormData(raw: ["fields": [
            ["key": "places", "type": "multiselect", "custom": true, "required": true,
             "minItems": 1, "maxItems": 2, "default": ["Library"]],
        ]])
        var answers = OCFormAnswers(form: form)
        answers.usingCustom.insert("places")
        answers.multiDraft["places"] = "  Park  "

        let eval = form.evaluate(answers)
        #expect(eval.errors.isEmpty)
        #expect(eval.answers["places"] == OCValue.array(["Library", "Park"]))
    }

    @Test func inactiveQuestionsDoNotOpenAnEmptyPager() {
        let form = OCFormData(raw: ["fields": [
            ["key": "enabled", "type": "boolean", "hidden": true, "default": false],
            ["key": "details", "type": "string", "required": true,
             "when": [["key": "enabled", "op": "eq", "value": true]]],
        ]])
        let eval = form.evaluate(OCFormAnswers(form: form))
        #expect(!OCFormReadiness.ready.presentsPager(form, evaluation: eval, targetIsValid: true))
        #expect(eval.answers == ["enabled": .bool(false)] && eval.errors.isEmpty)
    }

    @Test func sendingHiddenDefaultsDoesNotSkipTheForm() {
        let form = OCFormData(raw: ["fields": [
            ["key": "mode", "type": "string", "hidden": true, "default": "weekly"],
            ["key": "name", "type": "string"], ["key": "note", "type": "string"],
        ]])
        let eval = form.evaluate(OCFormAnswers(form: form))
        let visible = form.questions(in: eval)
        #expect(eval.answers["mode"] == "weekly" && visible.count == 2 && eval.errors.isEmpty)
        #expect(OCFormReadiness.ready.presentsPager(form, evaluation: eval, targetIsValid: true))
        #expect(!eval.shouldSkip(visible))
        #expect(OCFormEval().shouldSkip(visible))
        let external = OCFormData(raw: ["fields": [["key": "link", "type": "external"]]])
        let externalEval = external.evaluate(OCFormAnswers(form: external))
        #expect(!externalEval.shouldSkip(external.questions(in: externalEval)))
    }

    @Test(arguments: ["string", "boolean"])
    func aHiddenDefaultCanBeSentPastOneOptionalQuestion(_ type: String) {
        for required in [false, true] {
            let form = OCFormData(raw: ["fields": [
                ["key": "mode", "type": "string", "hidden": true, "default": "weekly"],
                ["key": "extra", "type": .string(type), "required": .bool(required)],
            ]])
            let eval = form.evaluate(OCFormAnswers(form: form))
            #expect(form.questions(in: eval).count == 1)
            #expect(eval.answers == ["mode": "weekly"])
            #expect(eval.hasValidAnswers == !required)
        }
    }

    @Test func aPickCanOnlyAdvanceOnceAndIsDroppedWhenLeaving() {
        var pick = OCDecisionPick()
        let first = UUID(), second = UUID()
        pick.pending = first
        let completed = pick.take(first)
        let replayed = pick.take(first)
        #expect(completed && !replayed)
        pick.pending = second
        let outdated = pick.take(first)
        #expect(!outdated && pick.pending == second)
        pick.pending = nil
        let afterLeaving = pick.take(second)
        #expect(!afterLeaving)
    }

    @Test func invalidNumericInputCanBeSubmittedForValidation() throws {
        let form = OCFormData(raw: ["fields": [["key": "count", "type": "integer", "required": true]]])
        let field = try #require(form.fields.first)
        var answers = OCFormAnswers(form: form)
        answers.strings[field.key] = " "
        #expect(!form.evaluate(answers).hasInput(for: field, values: answers))
        answers.strings[field.key] = "abc"
        let eval = form.evaluate(answers)
        #expect(eval.hasInput(for: field, values: answers) && eval.answers[field.key] == nil)
        #expect(eval.errors[field.key] == "Enter a whole number.")
    }

    @Test func twoOwnChoicesCanFillARequiredMultiselect() throws {
        let form = OCFormData(raw: ["fields": [
            ["key": "places", "type": "multiselect", "custom": true, "required": true, "minItems": 2, "maxItems": 2],
        ]])
        let field = try #require(form.fields.first)
        var answers = OCFormAnswers(form: form)
        answers.usingCustom.insert(field.key)
        answers.multiDraft[field.key] = "  Park  "
        answers.addCustomMulti(field)
        #expect(answers.customMultiText(field).isEmpty)
        answers.multiDraft[field.key] = "Home"
        #expect(form.evaluate(answers).answers[field.key] == ["Park", "Home"])
        #expect(form.evaluate(answers).errors.isEmpty)
        answers.addCustomMulti(field)
        answers.multiDraft[field.key] = "Library"
        answers.addCustomMulti(field)
        #expect(answers.multi[field.key] == ["Park", "Home"])
    }

    @Test func aFullPictureChoiceAllowsRemovalButNotAnotherChoice() throws {
        let form = OCFormData(raw: ["fields": [
            ["key": "cover", "type": "multiselect", "custom": true, "maxItems": 1, "options": [
                ["value": "a", "label": "A", "description": "Preview: a.png"],
                ["value": "b", "label": "B", "description": "Preview: b.png"],
            ]],
        ]])
        let field = try #require(form.fields.first)
        var answers = OCFormAnswers(form: form)
        let a = field.options[0].value, b = field.options[1].value
        answers.toggleMulti(a, in: field)
        #expect(answers.canToggleMulti(a, in: field) && !answers.canToggleMulti(b, in: field))
        answers.toggleMulti(b, in: field)
        #expect(form.evaluate(answers).answers[field.key] == ["a"])
        answers.usingCustom.insert(field.key)
        answers.multiDraft[field.key] = a
        answers.toggleMulti(a, in: field)
        #expect(form.evaluate(answers).answers[field.key] == nil)
        #expect(answers.canToggleMulti(b, in: field))
    }

    @Test func anOwnAnswerIsNotSentWhenTheQuestionIsFull() throws {
        let form = OCFormData(raw: ["fields": [
            ["key": "places", "type": "multiselect", "custom": true, "maxItems": 1, "default": ["Library"]],
        ]])
        let field = try #require(form.fields.first)
        var answers = OCFormAnswers(form: form)
        answers.multiDraft["places"] = "  Park  "
        #expect(answers.customMultiLimit(field) == nil, "Words left behind after going back don’t count.")
        answers.usingCustom.insert("places")
        #expect(answers.customMultiLimit(field) == "No more options can be added.")
        #expect(form.evaluate(answers).errors["places"] == "No more options can be added.")

        answers.multi["places"] = nil
        #expect(answers.customMultiLimit(field) == nil)
        #expect(form.evaluate(answers).errors.isEmpty)
        #expect(form.evaluate(answers).answers["places"] == ["Park"])
    }

    @Test(arguments: [404, 409, 0])
    func failedQuestionLoadLeavesOnlyLocalDismissalAvailable(status: Int) async throws {
        let client = OCSessionClient(api: try makeAPI())
        OCDecisionProtocol.responses.withLock { $0 = .init(status: status) }
        await #expect(throws: (any Error).self) {
            try await client.form("ses_fixture", formID: "form_fixture")
        }
        #expect(!OCFormReadiness.unavailable.allowsChange(status: "pending", targetIsValid: true, isBusy: false))
        #expect(OCDecisionProtocol.responses.withLock { $0.requests } == ["GET /api/session/ses_fixture/form/form_fixture"])
    }

    @Test(arguments: [404, 409, 0])
    func failedNativeWritesLeaveTheSheetClosable(status: Int) async throws {
        let api = try makeAPI()
        let client = OCSessionClient(api: api)
        var completed = false

        for operation in ["cancel question", "permission reply"] {
            OCDecisionProtocol.responses.withLock { $0 = .init(status: status) }
            let submission = OCDecisionSubmission<String>()
            let task = try #require(submission.start(operation) {
                if operation == "cancel question" {
                    try await client.cancelForm("ses_fixture", formID: "form_fixture")
                } else {
                    try await client.answerPermission("ses_fixture", requestID: "per_fixture", decision: .reject)
                }
            } onSuccess: { completed = true })
            await task.value
            #expect(!completed)
            #expect(!submission.isBusy)
            #expect(submission.error != nil)

            submission.invalidate()
            #expect(submission.error == nil)
            let requests = OCDecisionProtocol.responses.withLock { $0.requests }
            let expected = operation == "cancel question"
                ? "DELETE /api/session/ses_fixture/form/form_fixture"
                : "POST /api/session/ses_fixture/permission/per_fixture/reply"
            #expect(requests == [expected])
        }
    }

    @Test(arguments: [false, true])
    func invalidatedCompletionCannotDismissOrResetASubsequentSheet(returnsError: Bool) async throws {
        let submission = OCDecisionSubmission<String>()
        let oldReply = DecisionReplyGate()
        let newReply = DecisionReplyGate()
        var dismissals: [String] = []

        let oldTask = try #require(submission.start("old") {
            await oldReply.suspend()
            if returnsError { throw OCError("Old request changed.", status: 409) }
        } onSuccess: { dismissals.append("old") })
        await oldReply.waitUntilSuspended()
        #expect(submission.isBusy)
        #expect(submission.start("duplicate", operation: {}, onSuccess: {}) == nil)

        submission.invalidate()
        let newTask = try #require(submission.start("new") {
            await newReply.suspend()
        } onSuccess: { dismissals.append("new") })
        await newReply.waitUntilSuspended()

        await oldReply.release()
        await oldTask.value
        #expect(oldTask.isCancelled)
        #expect(dismissals.isEmpty)
        #expect(submission.action == "new")
        #expect(submission.error == nil)

        await newReply.release()
        await newTask.value
        #expect(!newTask.isCancelled)
        #expect(dismissals == ["new"])
        #expect(!submission.isBusy)
    }

    private func makeAPI() throws -> OCAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCDecisionProtocol.self]
        return try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                         transport: URLSession(configuration: configuration))
    }
}

private actor DecisionReplyGate {
    private var suspended: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func suspend() async {
        await withCheckedContinuation { continuation in
            suspended = continuation
            observer?.resume()
            observer = nil
        }
    }

    func waitUntilSuspended() async {
        guard suspended == nil else { return }
        await withCheckedContinuation { observer = $0 }
    }

    func release() {
        suspended?.resume()
        suspended = nil
    }
}

private final class OCDecisionProtocol: URLProtocol {
    struct State: Sendable {
        var status: Int
        var requests: [String] = []
    }

    static let responses = Mutex(State(status: 204))

    override static func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status = Self.responses.withLock {
            $0.requests.append(method + " " + url.path)
            return $0.status
        }
        if status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        } else if let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

import Foundation
import SwiftUI

/// A question and its answers, in the conversation where the person already is.
struct OCFormCard: View {
    let client: OCSessionClient
    let sessionID: String
    let item: OCValue
    /// The task that asks, when its question is answered from another conversation.
    var asking: String? = nil
    /// The question names no conversation, and another one that works in the same folder may have caused it.
    var unsure = false
    /// Where the asking conversation works. A question from an agent doesn't say.
    var folder: String? = nil
    var workspace: OCWorkspace? = nil
    var visible = true
    var typing: (Bool) -> Void = { _ in }
    /// Told what the answer was, in a few words.
    var said: (String) -> Void = { _ in }
    /// Told every answer, for the line that stays in the conversation.
    var sent: (OCSentDecisions?) -> Void = { _ in }
    let onComplete: () -> Void
    @Environment(\.ocOpenedParts) private var parts
    @Environment(\.ocArtifactDelivery) private var delivery
    @Environment(\.ocRowTitle) private var rowTitle
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if let question = OCMockupReview.Question(item) {
            if workspace?.showsArtifactDelivery(question.delivery(in: sessionID)) != false {
                VStack(alignment: .leading, spacing: 6) {
                    if rowTitle != question.words {
                        Text(verbatim: question.words).font(.callout.weight(.semibold))
                    }
                    if let open = parts?.openMockup {
                        Button("Open mockup", systemImage: "arrow.up.right") {
                            let item = question.openingItem(author: sessionID)
                            if workspace?.showsArtifactDelivery(item.delivery) != false { open(item) }
                        }
                            .buttonStyle(.plain)
                            .foregroundStyle(palette.accentInk)
                            .frame(minHeight: 44)
                    } else {
                        Text("Open the mockup in its chat.").foregroundStyle(palette.muted)
                    }
                }
                .modifier(OCDecisionFrame())
            }
        } else {
            let target = OCDecisionTarget(api: client.api, sessionID: sessionID, item: item)
            OCFormRequestView(client: client, target: target, item: item, asking: asking, unsure: unsure, folder: folder,
                              workspace: workspace, visible: visible, typing: typing, said: said, sent: sent, onComplete: onComplete)
                .environment(\.ocArtifactDelivery, item["metadata"]["tool"]["messageID"].string
                    .map { .init(session: sessionID, message: $0) } ?? delivery)
                .id(target)
        }
    }
}

enum OCFormReadiness: Equatable {
    case waiting, loading, ready, unavailable

    var isLoading: Bool { self == .waiting || self == .loading }

    func allowsChange(status: String, targetIsValid: Bool, isBusy: Bool) -> Bool {
        self == .ready && status == "pending" && targetIsValid && !isBusy
    }

    func presentsPager(_ form: OCFormData, evaluation: OCFormEval, targetIsValid: Bool) -> Bool {
        self == .ready && form.status == "pending" && targetIsValid && !form.questions(in: evaluation).isEmpty
    }
}

/// The question on screen, kept beside the answers.
struct OCFormPagerPosition: Hashable { let target: OCDecisionTarget }

/// One answer on its way, shared by every view of the same form and kept after the view leaves.
@MainActor @Observable
final class OCFormSend {
    let submission: OCDecisionSubmission<OCFormAction>
    private(set) var completed = false
    private let seal: @MainActor () -> Void
    private let rememberFailure: @MainActor (String?) -> Void

    /// Owned by one pairing's API. Keep only IDs after acknowledgement, never
    /// the form, its draft, or its callbacks. An old pending row can't unseal it.
    final class Store: Sendable {
        private struct Key: Hashable { let session: String; let request: String }
        @MainActor private final class Reference {
            weak var value: OCFormSend?
            init(_ value: OCFormSend) { self.value = value }
        }
        @MainActor private var opened: [Key: Reference] = [:]
        @MainActor private var acknowledged: Set<Key> = []
        @MainActor private var failures: [Key: String] = [:]

        @MainActor func send(for target: OCDecisionTarget) -> OCFormSend {
            guard target.isValid else { return OCFormSend(completed: false, seal: {}) }
            let key = Key(session: target.sessionID, request: target.requestID)
            if let existing = opened[key]?.value { return existing }
            if acknowledged.contains(key) { return OCFormSend(completed: true, seal: {}) }
            opened = opened.filter { $0.value.value != nil }
            let send = OCFormSend(completed: false, error: failures[key], rememberFailure: { [weak self] in
                self?.failures[key] = $0
            }) { [weak self] in
                self?.acknowledged.insert(key)
                self?.opened[key] = nil
                self?.failures[key] = nil
            }
            opened[key] = Reference(send)
            return send
        }
    }

    private init(completed: Bool, error: String? = nil, rememberFailure: @escaping @MainActor (String?) -> Void = { _ in },
                 seal: @escaping @MainActor () -> Void) {
        self.completed = completed
        self.submission = OCDecisionSubmission(error: error)
        self.rememberFailure = rememberFailure
        self.seal = seal
    }

    static func shared(for target: OCDecisionTarget) -> OCFormSend { target.formSends.send(for: target) }

    private func complete() {
        completed = true
        seal()
    }

    @discardableResult
    func start(_ action: OCFormAction, operation: @escaping @MainActor () async throws -> Void,
               onSuccess: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard !completed, !submission.isBusy else { return nil }
        rememberFailure(nil)
        // Keep this slot alive until the receipt, even if every card closes.
        return submission.start(action, operation: operation, onFailure: { self.rememberFailure($0) }) {
            self.complete()
            onSuccess()
        }
    }
}

private struct OCFormRequestView: View {
    private let client: OCSessionClient
    private let target: OCDecisionTarget
    private let asking: String?
    private let unsure: Bool
    private let folder: String?
    private let workspace: OCWorkspace?
    private let visible: Bool
    private let typing: (Bool) -> Void
    private let said: (String) -> Void
    private let sent: (OCSentDecisions?) -> Void
    private let onComplete: () -> Void

    @State private var raw: OCValue
    @State private var formAnswers: OCFormAnswers
    @State private var questionDraft: OCQuestionAnswerDraft?
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocRowTitle) private var row
    @State private var selection = OCDecisionSelection()
    @State private var readiness: OCFormReadiness
    @State private var formSend: OCFormSend
    @State private var page: Int
    @State private var errorMessage: String?
    /// OpenCode has the answer. The question can stay in the list until the next refresh.
    @State private var done = false
    @FocusState private var editing: String?

    init(client: OCSessionClient, target: OCDecisionTarget, item: OCValue, asking: String?, unsure: Bool, folder: String?,
         workspace: OCWorkspace?, visible: Bool,
         typing: @escaping (Bool) -> Void, said: @escaping (String) -> Void, sent: @escaping (OCSentDecisions?) -> Void,
         onComplete: @escaping () -> Void) {
        self.client = client
        self.target = target
        self.asking = asking
        self.unsure = unsure
        self.folder = folder
        self.workspace = workspace
        self.visible = visible
        self.typing = typing
        self.said = said
        self.sent = sent
        self.onComplete = onComplete
        let kept = OCUnsent.value(target, as: OCFormAnswers.self)
        let seed = kept ?? OCFormAnswers(form: OCFormData(raw: item))
        _raw = State(initialValue: item)
        let readiness: OCFormReadiness
        if !target.isValid { readiness = .unavailable }
        else { readiness = item["fields"].array.isEmpty ? .waiting : .ready }
        _readiness = State(initialValue: readiness)
        _formAnswers = State(initialValue: seed)
        _questionDraft = State(initialValue: workspace == nil ? nil : OCQuestionAnswerDraft.open(target: target, raw: item))
        _formSend = State(initialValue: OCFormSend.shared(for: target))
        _page = State(initialValue: OCUnsent.value(OCFormPagerPosition(target: target)) ?? 0)
    }

    private func finished(_ words: String) {
        if questionDraft == nil { OCUnsent.keep(nil as OCFormAnswers?, for: target) }
        OCUnsent.keep(nil as Int?, for: OCFormPagerPosition(target: target))
        done = true
        said(words)
        onComplete()
    }

    private var answers: OCFormAnswers { questionDraft?.answers ?? formAnswers }
    private var submission: OCDecisionSubmission<OCFormAction> { formSend.submission }
    private var blocksCommit: Bool { submission.isBusy || questionDraft?.blocksCommit == true }

    private var answersBinding: Binding<OCFormAnswers> {
        if let questionDraft {
            return Binding(get: { questionDraft.answers }, set: { questionDraft.answers = $0 })
        }
        return $formAnswers
    }

    var body: some View {
        if !done, questionDraft?.finished != true, !formSend.completed {
            let form = OCFormData(raw: raw)
            let eval = form.evaluate(answers)
            VStack(alignment: .leading, spacing: 6) {
                if form.status == "pending", let questionDraft, let workspace, let status = questionDraft.status {
                    OCQuestionDictationStatus(status: status, draft: questionDraft, workspace: workspace, visible: visible)
                }
                if readiness.presentsPager(form, evaluation: eval, targetIsValid: target.isValid) {
                    OCDecisionPager(form: form, answers: answersBinding, page: $page,
                                    pictures: pictures, asking: asking,
                                    note: unsure ? String(localized: "Another chat is working in the same folder, so this question may be from that one.") : nil,
                                    problem: errorMessage ?? submission.error, busy: submission.isBusy, editing: $editing,
                                    questionDraft: questionDraft, microphone: questionMicrophone,
                                    send: submit, skip: cancel)
                } else {
                    state(form, canSend: eval.hasValidAnswers)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("opencode.form")
            .environment(\.ocDecisionSelection, selection)
            .environment(\.ocDecisionCanSelectText, !submission.isBusy && questionDraft?.finishingCommit == nil)
            .onChange(of: answers) { _, answers in
                if questionDraft == nil, readiness == .ready, form.status == "pending", !submission.isBusy {
                    OCUnsent.keep(answers, for: target)
                }
            }
            .onChange(of: page) { _, page in OCUnsent.keep(page, for: OCFormPagerPosition(target: target)) }
            .onChange(of: editing != nil) { _, value in typing(value) }
            .ocTurnsInView(page)
            // The keyboard leaves only the field's line in view. Once it is there, the buttons below come along.
            .ocKeepsTypingInView(editing != nil)
            .task { await loadIfNeeded() }
            .onDisappear {
                if editing != nil { typing(false) }
                // The answer on its way outlives either view and finishes into the same shared state.
            }
        }
    }

    /// Everything but a question that can be answered.
    private func state(_ form: OCFormData, canSend: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            let title = row == nil ? form.summary : ""
            if !title.isEmpty {
                OCDecisionText(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("opencode.form.title")
            }
            if let asking { Text("Asked by \(asking)").font(.footnote).foregroundStyle(palette.muted) }
            if !target.isValid {
                note("This question is missing required details.")
            } else if readiness.isLoading {
                ProgressView("Loading question")
            } else if form.status == "cancelled" {
                note("This question was cancelled.")
                if let message = form.cancelMessage, !message.isEmpty { OCDecisionText(message).foregroundStyle(palette.muted) }
            } else if form.status == "answered" {
                answered(form)
            } else if readiness == .ready {
                note("This question has nothing to answer.")
                OCCardButton("Skip", .quiet, busy: submission.isBusy, action: cancel)
                    .disabled(blocksCommit)
                    .accessibilityIdentifier("opencode.form.cancel")
                if canSend {
                    OCCardButton("Send", .main, busy: submission.isBusy, action: submit)
                        .disabled(blocksCommit)
                        .accessibilityIdentifier("opencode.form.submit")
                }
            }
            if let error = errorMessage ?? submission.error {
                Label { OCDecisionText(error) } icon: { Image(systemName: "exclamationmark.circle") }
                    .font(.footnote).foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
            }
            if target.isValid, readiness == .unavailable {
                OCCardButton("Try again", .main) {
                    errorMessage = nil
                    readiness = .waiting
                    Task { await loadIfNeeded() }
                }
                .accessibilityIdentifier("opencode.form.retry")
            }
        }
        .foregroundStyle(palette.ink)
        .modifier(OCDecisionFrame())
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func answered(_ form: OCFormData) -> some View {
        let active = form.activeKeys(for: form.submittedAnswer)
        note("Already answered.")
        ForEach(form.fields.filter { !$0.hidden && active.contains($0.key) }) { field in
            if let summary = field.displayAnswer(form.submittedAnswer[field.key]) {
                VStack(alignment: .leading, spacing: 4) {
                    OCDecisionText(field.title).font(.subheadline.weight(.semibold))
                    OCDecisionText(summary, verbatim: true).foregroundStyle(palette.muted)
                }
            }
        }
    }

    private var pictures: OCDecisionPictures? {
        projectFolder.map { OCDecisionPictures(api: client.api, directory: $0) }
    }

    private var directory: String? { raw["location"]["directory"].string }
    private var projectFolder: String? { OCDecisionPictures.folder(for: raw, fallback: folder) }

    private var questionMicrophone: ((OCFormField) -> OCQuestionMicrophone?)? {
        guard let workspace, workspace.api.scopeID == client.api.scopeID,
              let questionDraft, let directory = projectFolder else { return nil }
        return { field in
            guard questionDraft.showsControl(for: field),
                  let destination = questionDraft.destination(for: field) else { return nil }
            return OCQuestionMicrophone(workspace: workspace, directory: directory, visible: visible, draft: questionDraft,
                                        field: field, destination: destination)
        }
    }

    private func loadIfNeeded() async {
        guard readiness == .waiting else { return }
        readiness = .loading
        let directory = self.directory
        do {
            let loaded = try await client.form(target.sessionID, formID: target.requestID, directory: directory)
            try Task.checkCancellation()
            guard OCDecisionTarget(api: client.api, sessionID: target.sessionID, item: loaded) == target else {
                throw OCError("OpenCode returned a different question.")
            }
            let restored = OCServiceQuestion.reloaded(loaded, sessionID: target.sessionID, directory: directory)
            raw = restored
            formAnswers = OCUnsent.value(target) ?? OCFormAnswers(form: OCFormData(raw: restored))
            if workspace != nil { questionDraft = OCQuestionAnswerDraft.open(target: target, raw: restored) }
            readiness = .ready
        } catch {
            guard !Task.isCancelled else { return }
            readiness = .unavailable
            errorMessage = String(localized: "Couldn’t load this question.")
        }
    }

    private func submit() {
        let form = OCFormData(raw: raw)
        guard allowsChange(form, isBusy: submission.isBusy || questionDraft?.finishingCommit != nil) else { return }
        if let questionDraft, questionDraft.dictation.busy {
            questionDraft.afterDictation(.send) { submitCurrentAnswer(afterDictation: true) }
        } else {
            submitCurrentAnswer(allowingCurrentText: questionDraft?.hasIncompleteDictation == true)
        }
    }

    /// Validate and build the payload after the last words have landed, not from the live preview.
    private func submitCurrentAnswer(afterDictation: Bool = false, allowingCurrentText: Bool = false) {
        let form = OCFormData(raw: raw), eval = form.evaluate(answers)
        guard allowsChange(form, isBusy: submission.isBusy || questionDraft?.dictation.busy == true) else { return }
        if !eval.errors.isEmpty {
            errorMessage = form.questions(in: eval).compactMap { eval.errors[$0.key] }.first
            return
        }
        // Going on without a single answer means skipping. A page to open in the browser has nothing to answer.
        if eval.shouldSkip(form.questions(in: eval)) {
            if afterDictation || allowingCurrentText {
                errorMessage = String(localized: "There’s no answer to send yet.")
            } else { cancel() }
            return
        }
        errorMessage = nil
        editing = nil
        let client = client, target = target, directory = directory
        startSubmission(.answer, allowingCurrentText: allowingCurrentText) {
            // Leaving the chat must not take back an answer that is on its way.
            try await Task { try await client.answerForm(target.sessionID, formID: target.requestID, directory: directory,
                                                    values: .object(eval.answers)) }.value
        } onSuccess: {
            OCTap.light()
            sent(OCSentDecisions(form: form, answers: eval.answers, raw: raw))
            finished(form.words(for: eval.answers))
        }
    }

    private func cancel() {
        let form = OCFormData(raw: raw)
        guard allowsChange(form, isBusy: blocksCommit) else { return }
        errorMessage = nil
        editing = nil
        let client = client, target = target, directory = directory
        startSubmission(.cancel) {
            try await Task { try await client.cancelForm(target.sessionID, formID: target.requestID, directory: directory,
                                                    message: OCSessionClient.skippedQuestion) }.value
        } onSuccess: {
            sent(OCSentDecisions(form: form, answers: [:], raw: raw))
            finished(String(localized: "Skipped"))
        }
    }

    private func allowsChange(_ form: OCFormData, isBusy: Bool) -> Bool {
        !selection.isActive && questionDraft?.finished != true && !formSend.completed &&
            readiness.allowsChange(status: form.status, targetIsValid: target.isValid, isBusy: isBusy)
    }

    private func startSubmission(_ action: OCFormAction, allowingCurrentText: Bool = false,
                                 operation: @escaping @MainActor () async throws -> Void,
                                 onSuccess: @escaping @MainActor () -> Void) {
        if let questionDraft {
            questionDraft.startSubmission(action, allowingCurrentText: allowingCurrentText, operation: operation, onSuccess: onSuccess)
        }
        else {
            formSend.start(action, operation: operation, onSuccess: onSuccess)
        }
    }

}

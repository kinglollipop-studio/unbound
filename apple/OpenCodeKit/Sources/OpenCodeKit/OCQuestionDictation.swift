import SwiftUI

/// Question controls can be behind a cover even when their scroll view hasn't moved.
struct OCQuestionControlVisibility {
    let presented: Bool
    let covered: Bool
    /// A surface without a scroll reading is not necessarily offscreen.
    var inViewport: Bool? = nil
    var windowCovered = false

    var reachable: Bool { presented && !covered && !windowCovered && inViewport != false }
}

extension EnvironmentValues {
    @Entry var ocQuestionEditorCovered = false
}

extension View {
    /// Layers block only the question controls behind them, not chat or task dictation.
    func ocCoversQuestionEditors(_ covered: Bool) -> some View {
        modifier(OCQuestionEditorCover(covered: covered))
    }
}

private struct OCQuestionEditorCover: ViewModifier {
    let covered: Bool
    @Environment(\.ocQuestionEditorCovered) private var inherited

    func body(content: Content) -> some View {
        content.environment(\.ocQuestionEditorCovered, inherited || covered)
    }
}

enum OCFormAction: Equatable { case answer, cancel }

/// A native question's answers outlive its editor, including while the last words arrive.
/// Like other unsent form answers, they are kept in memory only.
@MainActor @Observable
final class OCQuestionAnswerDraft {
    private final class Reference {
        weak var draft: OCQuestionAnswerDraft?
        init(_ draft: OCQuestionAnswerDraft) { self.draft = draft }
    }

    private static var shown: [OCDecisionTarget: Reference] = [:]
    private let target: OCDecisionTarget
    var answers: OCFormAnswers {
        didSet {
            guard !finished, answers != oldValue else { return }
            OCUnsent.keep(self, for: target)
            if !writingTranscript, let field,
               text(in: oldValue, field: field) != text(in: answers, field: field) {
                dictation.edited(text(in: answers, field: field))
            }
        }
    }
    let dictation: OCDictation
    private let formSend: OCFormSend
    var submission: OCDecisionSubmission<OCFormAction> { formSend.submission }
    private var field: OCFormField?
    private var editorID: UUID?
    @ObservationIgnored private var writingTranscript = false
    private let commit = OCEditorDictationCommit<Commit>()
    private(set) var finished = false

    enum Commit: Equatable { case send, next }

    var finishingCommit: Commit? { commit.kind }
    var hasIncompleteDictation: Bool { dictation.control.canRetry || dictation.issue != nil }
    var blocksCommit: Bool { commit.kind != nil || dictation.busy || dictation.control.canRetry }
    var acceptsMicStart: Bool { !finished && !submission.isBusy && !blocksCommit }

    func acceptsMicRetry(in field: OCFormField) -> Bool {
        !finished && !submission.isBusy && commit.kind == nil && self.field?.id == field.id
    }

    enum Status: Equatable { case finishing, transcribing, retry, incomplete }

    var status: Status? {
        switch dictation.control.phase {
        case .finishing: .finishing
        case .transcribing: .transcribing
        case .idle where dictation.control.canRetry: .retry
        case .idle where dictation.issue != nil: .incomplete
        default: nil
        }
    }

    private init(target: OCDecisionTarget, answers: OCFormAnswers, dictation: OCDictation, formSend: OCFormSend) {
        self.target = target
        self.answers = answers
        self.dictation = dictation
        self.formSend = formSend
    }

    static func open(target: OCDecisionTarget, raw: OCValue,
                     makeDictation: @MainActor () -> OCDictation = { OCDictation() }) -> OCQuestionAnswerDraft? {
        let form = OCFormData(raw: raw)
        guard target.isValid, target.sessionID != OCServiceQuestion.owner, form.status == "pending",
              !form.fields.isEmpty, OCSessionClient.isAgentQuestion(raw) else { return nil }
        let formSend = OCFormSend.shared(for: target)
        guard !formSend.completed else { return nil }
        if let draft = OCUnsent.value(target, as: OCQuestionAnswerDraft.self) { return draft }
        if let draft = shown[target]?.draft { return draft }
        let answers = OCUnsent.value(target, as: OCFormAnswers.self) ?? OCFormAnswers(form: form)
        let draft = OCQuestionAnswerDraft(target: target, answers: answers, dictation: makeDictation(), formSend: formSend)
        shown = shown.filter { $0.value.draft != nil }
        shown[target] = Reference(draft)
        return draft
    }

    func showsControl(for field: OCFormField) -> Bool {
        switch status {
        case .finishing, .transcribing: false
        // An error with nothing left to retry doesn't hold the microphone or other questions.
        case .incomplete: true
        case .retry, nil: !dictation.needsDraft || self.field?.id == field.id
        }
    }

    func blocksEdit(for field: OCFormField) -> Bool {
        finished || submission.isBusy || commit.kind != nil || (blocksCommit && self.field?.id == field.id)
    }

    /// Like composer Send, stop capture now and act only after the final transcript reaches its field.
    @discardableResult
    func afterDictation(_ kind: Commit, perform: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !finished, !submission.isBusy, commit.kind == nil, dictation.busy else { return nil }
        return commit.afterDictation(kind, using: dictation, perform: perform)
    }

    @discardableResult
    func startSubmission(_ action: OCFormAction, allowingCurrentText: Bool = false,
                         operation: @escaping @MainActor () async throws -> Void,
                         onSuccess: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        if action == .answer, dictation.listening {
            return afterDictation(.send) { await self.startSubmission(action, operation: operation, onSuccess: onSuccess)?.value }
        }
        guard !finished, commit.kind == nil, !dictation.busy,
              !dictation.control.canRetry || (action == .answer && allowingCurrentText) else { return nil }
        return formSend.start(action, operation: operation) {
            self.finish()
            onSuccess()
        }
    }

    func scope(for field: OCFormField, directory: String) -> OCDictationControl.Scope {
        .init(server: target.server, directory: directory, context: "\(target.sessionID)/\(target.requestID)/\(field.id)")
    }

    func keepPage(_ page: Int) { OCUnsent.keep(page, for: OCFormPagerPosition(target: target)) }

    func destination(for field: OCFormField) -> OCDictation.Destination? {
        guard !finished, !submission.isBusy, !field.hidden, field.format == nil else { return nil }
        let custom = field.custom && answers.usingCustom.contains(field.key)
        let multi = field.type == "multiselect"
        guard (multi && custom) || (field.type == "string" && (field.options.isEmpty || custom)) else { return nil }

        // Capture this field, not the editor's current page or focus. Only a card action arms a send.
        let key = field.key
        return .init(text: Binding(get: { [weak self] in
            guard let self else { return "" }
            return text(in: answers, field: field)
        }, set: { [weak self] text in
            guard let self, !finished else { return }
            writingTranscript = true
            defer { writingTranscript = false }
            if multi { answers.multiDraft[key] = text } else { answers.strings[key] = text }
        }), save: { [weak self] in self?.finished == false }, send: { [weak self] in
            guard let self, !finished else { return true }
            await commit.perform()
            // The card owns validation, server errors and the draft; don't show a chat-send error.
            return true
        })
    }

    private func text(in answers: OCFormAnswers, field: OCFormField) -> String {
        (field.type == "multiselect" ? answers.multiDraft[field.key] : answers.strings[field.key]) ?? ""
    }

    @discardableResult
    func started(in field: OCFormField, editor: UUID? = nil) -> Bool {
        guard !finished, !submission.isBusy else {
            dictation.cancel()
            return false
        }
        self.field = field
        editorID = editor
        OCUnsent.keep(self, for: target)
        return true
    }

    func leave(_ fieldID: String, editor: UUID? = nil) {
        if field?.id == fieldID, editorID == editor { dictation.leave() }
    }

    func editorAvailabilityChanged(_ fieldID: String, editor: UUID, available: Bool) {
        if !available { leave(fieldID, editor: editor) }
    }

    func finish() {
        finished = true
        commit.cancel()
        dictation.cancel()
        if OCUnsent.value(target, as: OCQuestionAnswerDraft.self) === self {
            OCUnsent.keep(nil as OCQuestionAnswerDraft?, for: target)
        }
    }
}

struct OCQuestionMicrophone: View {
    let workspace: OCWorkspace
    let directory: String
    let visible: Bool
    let draft: OCQuestionAnswerDraft
    let field: OCFormField
    let destination: OCDictation.Destination
    @State private var editor = UUID()
    @State private var inViewport: Bool?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.ocCovered) private var covered
    @Environment(\.ocQuestionEditorCovered) private var editorCovered
    @Environment(\.ocWindowCovered) private var windowCovered
    @Environment(\.scenePhase) private var phase

    private var available: Bool {
        OCQuestionControlVisibility(presented: visible && enabled, covered: covered || editorCovered,
                                    inViewport: inViewport, windowCovered: windowCovered).reachable
    }

    var body: some View {
        button(available: { available }, editor: editor)
            .accessibilityIdentifier("opencode.form.dictation")
            // Measure the fixed-size mic/Stop itself, not a potentially very tall card.
            .onScrollVisibilityChange(threshold: 0.5) { inViewport = $0 }
            .onChange(of: available, initial: true) { _, available in
                draft.editorAvailabilityChanged(field.id, editor: editor, available: available)
            }
            .onChange(of: phase) { _, phase in
                if phase == .background { draft.leave(field.id, editor: editor) }
            }
            .onDisappear { draft.leave(field.id, editor: editor) }
    }

    func button(available: @escaping () -> Bool, editor: UUID) -> OCDictationButton {
        func canUseMicrophone() -> Bool { available() && workspace.canDictateEditor(draft.dictation) }
        return OCDictationButton(api: workspace.api, directory: directory, dictation: draft.dictation,
                                 context: draft.scope(for: field, directory: directory).context,
                                 enabled: canUseMicrophone(), visible: available(), destination: destination,
                                 canStart: { canUseMicrophone() && draft.acceptsMicStart },
                                 canRetry: { canUseMicrophone() && draft.acceptsMicRetry(in: field) },
                                 tracksEdits: false, onStart: {
            if draft.started(in: field, editor: editor) { workspace.dictatingEditor(draft.dictation) }
        })
    }
}

/// After capture, stopping and recovery belong to the request, not to the visible field.
struct OCQuestionDictationStatus: View {
    let status: OCQuestionAnswerDraft.Status
    let draft: OCQuestionAnswerDraft
    let workspace: OCWorkspace
    let visible: Bool
    @Environment(\.isEnabled) private var enabled
    @Environment(\.ocCovered) private var covered
    @Environment(\.ocQuestionEditorCovered) private var editorCovered
    @Environment(\.scenePhase) private var phase
    @Environment(\.duetPalette) private var palette

    private var available: Bool {
        OCQuestionControlVisibility(presented: visible && enabled && phase == .active && !draft.submission.isBusy,
                                    covered: covered || editorCovered).reachable
    }

    var body: some View {
        switch status {
        case .retry: recovery
        case .incomplete:
            VStack(alignment: .leading, spacing: 4) {
                Text("Dictation didn’t finish. Your current answer is still here.")
                    .font(.footnote).foregroundStyle(palette.warn)
                Button("Discard", role: .destructive) {
                    if available { draft.dictation.discardRecording() }
                }
                .font(.subheadline)
                .frame(minHeight: 44)
                .disabled(!available)
                .accessibilityIdentifier("opencode.form.dictation.discard")
            }
        case .finishing, .transcribing: progress
        }
    }

    private var progress: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { progressLabel; stop }
            VStack(alignment: .leading, spacing: 4) { progressLabel; stop }
        }
        .accessibilityIdentifier("opencode.form.dictationStatus")
    }

    private var progressLabel: some View {
        let label: LocalizedStringKey = if draft.dictation.control.stopAfterCapture { "Keeping the recording…" }
            else if status == .finishing { "Finishing the recording…" }
            else { "Transcribing your answer…" }
        return HStack(spacing: 6) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(label)
                .font(.footnote).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var stop: some View {
        OCCardButton("Stop transcribing", .quiet) {
            guard available else { return }
            draft.dictation.stopTranscribing()
        }
        .disabled(!available || draft.dictation.control.stopAfterCapture)
        .accessibilityIdentifier("opencode.form.dictation.stop")
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Some words couldn’t be transcribed. Your recording and current answer are still here.")
                .font(.footnote).foregroundStyle(palette.warn)
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading, spacing: 4) { actions }
            }
        }
        .accessibilityIdentifier("opencode.form.dictationRecovery")
    }

    @ViewBuilder private var actions: some View {
        OCCardButton("Retry dictation") {
            guard available, workspace.canDictateEditor(draft.dictation),
                  draft.dictation.control.canRetry else { return }
            draft.dictation.retry()
            workspace.dictatingEditor(draft.dictation)
        }
        .disabled(!available || !workspace.canDictateEditor(draft.dictation))
        Button("Discard recording", role: .destructive) {
            if available { draft.dictation.discardRecording() }
        }
            .font(.subheadline)
            .frame(minHeight: 44)
            .disabled(!available)
            .accessibilityIdentifier("opencode.form.dictation.discard")
    }
}

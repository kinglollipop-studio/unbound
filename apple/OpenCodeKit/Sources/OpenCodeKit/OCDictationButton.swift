#if os(iOS) || os(macOS)
import AVFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct OCDictationButton: View {
    let api: OCAPI
    let directory: String
    let dictation: OCDictation
    let context: String
    let enabled: Bool
    /// False while something covers the message box. Dictation goes on without it.
    var visible = true
    let destination: OCDictation.Destination
    var canStart: () -> Bool = { true }
    var canRetry: (() -> Bool)? = nil
    var tracksEdits = true
    let onStart: () -> Void

    @State private var box = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.ocDecisionApp) private var app
    @Environment(\.duetPalette) private var palette

    private var control: OCDictationControl { dictation.control }

    var body: some View {
        Button {
            guard scenePhase == .active else { return }
            switch control.phase {
            case .idle:
                if control.canRetry { retry(in: scenePhase); return }
                guard enabled, canStart() else { return }
                let preference = Result { try OCVoiceSettingsStore.shared.dictation(api: api) }
                let choice = try? preference.get()
                let service = OCTranscriptionClient(api: api).dictation(directory: directory, preference: preference)
                dictation.start(scope: .init(server: api.scopeID, directory: directory, context: context),
                                to: destination, resolve: service.resolve, transcribe: service.transcribe, choice: choice,
                                stalled: { if choice != .apple { api.leaveConnection() } })
                if dictation.busy { onStart() }
            case .recording:
                control.stop()
            case .checking, .preparing:
                dictation.cancel()
            case .finishing:
                break
            case .transcribing:
                dictation.stopTranscribing()
            }
        } label: {
            Group {
                switch control.phase {
                case .idle:
                    // A tap finishes the kept recording instead of starting a new one.
                    Image(systemName: control.canRetry ? "arrow.clockwise" : "mic").font(.title3).foregroundStyle(palette.ink)
                case .recording:
                    Image(systemName: "stop.circle.fill").font(.title3).foregroundStyle(palette.warn)
                case .checking, .preparing, .finishing, .transcribing:
                    ZStack {
                        ProgressView().controlSize(.small)
                        if control.phase.acceptsTap {
                            Image(systemName: "xmark")
                                .font(.system(size: 7, weight: .semibold))
                                .foregroundStyle(palette.ink)
                        }
                    }
                }
            }
            .ocIconSize()
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(control.canRetry ? "Retry dictation" : control.phase.action)
        .accessibilityValue(control.phase.status)
        .accessibilityHint(control.phase == .idle && !control.canRetry ? "Adds spoken words to your draft." : "")
        .help(control.canRetry ? "Retry dictation" : control.phase.help)
        .disabled(!control.phase.acceptsTap || (!enabled && !dictation.busy))
        .opacity(enabled || dictation.busy ? 1 : 0.45)
        .onChange(of: destination.text.wrappedValue) { _, text in
            if tracksEdits { dictation.edited(text) }
        }
        .onChange(of: visible, initial: true) { dictation.shows(visible, in: box) }
        .onAppear { dictation.shows(visible, in: box) }
        .onDisappear { dictation.shows(false, in: box) }
        .alert("Dictation stopped", isPresented: Binding(
            get: { enabled && dictation.issue != nil },
            set: { if !$0 { dictation.dismissIssue() } }
        )) {
            if deniedMicrophone, let settings = Self.microphoneSettings {
                Button("Open settings") {
                    dictation.dismissIssue()
                    openURL(settings)
                }
            }
            if let app, !deniedMicrophone {
                Button("Dictation settings") {
                    dictation.dismissIssue()
                    app.openDictationSettings()
                }
            }
            if control.canRetry {
                retryButton { scenePhase }
                Button("Discard recording", role: .destructive) { dictation.discardRecording() }
            }
            Button(control.canRetry ? "Later" : "OK", role: .cancel) { dictation.dismissIssue() }
        } message: {
            if let issue = dictation.issue { Text(issue) }
        }
    }

    func retryButton(scenePhase: @escaping () -> ScenePhase) -> Button<Text> {
        Button("Try again") { retry(in: scenePhase()) }
    }

    private func retry(in scenePhase: ScenePhase) {
        guard scenePhase == .active, enabled, (canRetry ?? canStart)(), control.canRetry else { return }
        dictation.retry()
        if dictation.busy { onStart() }
    }

    /// macOS and iOS ask once. After a no, only their settings can change it.
    private var deniedMicrophone: Bool {
        dictation.issue == OCVoiceRecorder.Issue.permission.errorDescription
            && AVCaptureDevice.authorizationStatus(for: .audio) == .denied
    }

    static var microphoneSettings: URL? {
        #if os(iOS)
        URL(string: UIApplication.openSettingsURLString)
        #else
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        #endif
    }
}

/// Retry or discard a recording kept after its last words couldn't be written out.
struct OCDictationKeptBar: View {
    let dictation: OCDictation
    var enabled = true
    var idPrefix = "dictation.kept"
    var retry: (@MainActor () -> Void)? = nil
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if dictation.control.canRetry, !dictation.busy {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { message; Spacer(minLength: 4); actions }
                VStack(alignment: .leading, spacing: 2) { message; actions }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(idPrefix)
        }
    }

    private var message: some View {
        Label("Recording kept", systemImage: "mic.slash")
            .font(.footnote).foregroundStyle(palette.muted).lineLimit(2)
            .frame(minWidth: 0, alignment: .leading)
    }

    private var actions: some View {
        HStack(spacing: 2) {
            OCBarAction(title: "Try again", tint: palette.accentInk) { retryRecording() }
                .disabled(!enabled)
                .accessibilityIdentifier(idPrefix + ".retry")
            OCBarAction(title: "Discard", tint: palette.warn) { discardRecording() }
                .disabled(!enabled)
                .accessibilityIdentifier(idPrefix + ".discard")
        }
    }

    private func retryRecording() {
        guard enabled, dictation.control.canRetry else { return }
        if let retry { retry() } else { dictation.retry() }
    }

    private func discardRecording() {
        guard enabled, dictation.control.canRetry else { return }
        dictation.discardRecording()
    }
}

extension OCTranscriptionClient {
    @MainActor func dictation(directory: String, preference: Result<OCDictationChoice?, Error> = .success(nil))
        -> (resolve: OCDictationControl.Resolve, transcribe: OCDictationControl.Transcribe) {
        // An empty provider cannot be returned by OpenCode. This value stays in the clip controller.
        let apple = OCModelReference(providerID: "", modelID: "apple")
        let device = OCAppleDictation()
        var selected: OCDictationChoice?
        var autoLanguage: Bool?
        return ({
            if let selected { return selected.reference ?? apple }
            // With no saved choice, dictation finds its model as it did before there was a choice.
            guard let saved = try preference.get() else { return try await resolveModel(directory: directory) }
            if saved == .apple {
                try await device.prepare()
                selected = .apple
                return apple
            }
            let catalog = try await dictationCatalog(directory: directory)
            try Task.checkCancellation()
            let choice = try catalog.resolve(saved)
            guard let reference = choice.reference else { throw OCTranscriptionError.invalidResponse }
            let model = catalog.models.first { $0.choice == choice }
            if model?.openAI == true, try await !hasOpenAIKey(directory: catalog.directory) {
                throw OCTranscriptionError.openAIKeyRequired
            }
            try Task.checkCancellation()
            selected = choice
            autoLanguage = model?.usesAutoLanguage
            return reference
        }, { wav, model in
            if model == apple { return try await device.transcribe(wav) }
            if let selected {
                return try await transcribeDictation(wav: wav, directory: directory, choice: selected,
                                                     usesAutoLanguage: autoLanguage)
            }
            return try await transcribe(wav: wav, directory: directory, language: "auto", model: model)
        })
    }
}

@MainActor
protocol OCDictationRecording: AnyObject {
    func start(keeping kept: OCKeptRecording?,
               onCompletion: @escaping @MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void) async throws
    func capturedAudio(from offset: Int) async -> Data
    func stop()
    func cancel()
}

extension OCVoiceRecorder: OCDictationRecording {}

@MainActor
@Observable
final class OCDictationControl {
    enum Phase {
        case idle, checking, preparing, recording, finishing, transcribing

        var acceptsTap: Bool { self != .finishing }

        var action: LocalizedStringKey {
            switch self {
            case .idle: "Start dictation"
            case .checking, .preparing: "Cancel dictation"
            case .recording: "Stop dictation"
            case .finishing: "Finishing the recording"
            case .transcribing: "Stop transcribing"
            }
        }

        var status: LocalizedStringKey {
            switch self {
            case .idle: ""
            case .checking: "Getting dictation ready"
            case .preparing: "Preparing the microphone"
            case .recording: "Recording. Words appear in your draft."
            case .finishing: ""
            case .transcribing: "Writing out your words"
            }
        }

        var help: LocalizedStringKey {
            switch self {
            case .idle: "Dictate"
            case .recording: "Stop and finish transcribing"
            case .checking: "Getting dictation ready. Click to cancel."
            case .preparing: "Preparing the microphone. Click to cancel."
            case .finishing: "Finishing the recording"
            case .transcribing: "Writing out your words. Click to stop and keep the recording."
            }
        }
    }

    struct Scope: Equatable {
        let server: UUID
        let directory: String
        let context: String
    }

    struct Outcome: Equatable {
        enum Result: Equatable {
            case transcript(String)
            case failure(String)
        }

        let id: UUID
        let scope: Scope
        let result: Result
        /// Why recording ended before the owner stopped it.
        var notice: String?
        /// The owner chose Send, and every word is in the transcript.
        var send = false

        /// Adds the transcript, replacing any live words it finishes.
        func appending(to draft: String, in currentScope: Scope, live: OCLiveDraft = OCLiveDraft()) -> String? {
            guard scope == currentScope, case let .transcript(transcript) = result else { return nil }
            var live = live
            return live.apply(transcript, to: draft)
        }
    }

    struct Live: Equatable {
        let scope: Scope
        let text: String
    }

    struct LivePosition {
        let end: Int
        let restart: Int
        let settled: String
    }

    typealias Resolve = @MainActor () async throws -> OCModelReference
    typealias Transcribe = @MainActor (Data, OCModelReference) async throws -> String

    /// Writes out one recording. It looks the server's model up once and keeps using it.
    @MainActor private final class Transcriber {
        private let resolve: Resolve
        private let transcribe: Transcribe
        private var model: OCModelReference?
        /// Since when the server hasn't had the model. A reload brings it back within minutes.
        var missingSince: ContinuousClock.Instant?

        init(resolve: @escaping Resolve, transcribe: @escaping Transcribe) {
            self.resolve = resolve
            self.transcribe = transcribe
        }

        func findModel() async throws -> OCModelReference {
            if let model { return model }
            let found = try await noticing(resolve)
            model = found
            return found
        }

        /// Returns no words for a clip without speech.
        func words(in wav: Data) async throws -> String {
            let model = try await findModel()
            let words = try await noticing {
                do { return try await self.transcribe(wav, model) } catch OCTranscriptionError.noSpeech { return "" }
            }
            missingSince = nil
            return words
        }

        private func noticing<T>(_ request: () async throws -> T) async throws -> T {
            do { return try await request() } catch OCTranscriptionError.modelLoading {
                missingSince = missingSince ?? .now
                throw OCTranscriptionError.modelLoading
            }
        }
    }

    /// A stopped recording whose transcription hasn't finished.
    private struct Unfinished {
        let scope: Scope
        let transcriber: Transcriber
        let recording: OCVoiceRecorder.Recording
    }

    /// What the live clips on their way say about the link and the server.
    private struct Pace {
        static let mostPreviews = 3

        var patience: Duration
        var previews = 0
        var settling: OCLiveDictation.Clip?
        var stall: ContinuousClock.Instant?
        /// After a failed request, no clip is sent before this.
        var rest: ContinuousClock.Instant?
        /// Bytes a second the link carried at least. The best answers tell, because the others waited
        /// for the server. It fades slowly, and a stall starts it over.
        private var rate = 0.0
        /// When the link has surely carried the last clip. Nil if that takes too long to send another beside it.
        private var carried: ContinuousClock.Instant?

        /// Clips overlap while they wait for the server, but never in a slow upload,
        /// where each would only hold up the others.
        var hasRoom: Bool {
            guard previews < Self.mostPreviews, rest.map({ $0 <= .now }) ?? true else { return false }
            return previews == 0 && settling == nil || carried.map { $0 <= .now } ?? false
        }

        mutating func sent(_ bytes: Int, limit: Duration) {
            let time = rate > 0 ? .seconds(Double(bytes) / rate) : limit * 2
            carried = time < limit ? .now + time : nil
        }

        mutating func stalled() {
            stall = .now
            rate = 0
            // A link that is only slow gets the time it needs.
            patience *= 2
        }

        mutating func answered(_ bytes: Int, after turn: Duration) {
            rate = max(rate * 0.98, Double(bytes) / max(turn / .seconds(1), 0.001))
        }
    }

    private let recorder: any OCDictationRecording
    private let liveInterval: Duration
    private var active: UUID?
    private var unfinished: Unfinished?
    private var sendsWhenDone = false
    private(set) var stopAfterCapture = false
    @ObservationIgnored private var dictation = OCLiveDictation()
    /// Where the audio behind the words in the draft ends.
    @ObservationIgnored private(set) var shownEnd = 0
    /// Counts edits to those words. A clip sent before one no longer fits.
    @ObservationIgnored private var edits = 0
    @ObservationIgnored private(set) var operation: Task<Void, Never>?
    @ObservationIgnored private(set) var liveOperation: Task<Void, Never>?
    /// The better pass over a finished passage. Live clips go on beside it, so new words never wait for it.
    @ObservationIgnored private var passageOperation: Task<Void, Never>?
    @ObservationIgnored private var passageFailures = 0
    @ObservationIgnored private var passageRest: ContinuousClock.Instant?
    @ObservationIgnored private var passage: (clip: OCLiveDictation.Clip, words: String)?
    @ObservationIgnored private var pace = Pace(patience: .zero)
    private(set) var phase = Phase.idle {
        didSet { if phase != oldValue { onPhase?(phase) } }
    }
    private(set) var live: Live?
    private(set) var outcome: Outcome?
    @ObservationIgnored var onPhase: (@MainActor (Phase) -> Void)?
    /// Returns false when the draft was edited and couldn't take the words.
    @ObservationIgnored var onLive: (@MainActor (String, LivePosition) -> Bool)?
    /// Called once when a dictation ends by itself, with no outcome if it was canceled.
    @ObservationIgnored var onEnd: (@MainActor (Outcome?) -> Void)?

    init(recorder: any OCDictationRecording, liveInterval: Duration = .seconds(1)) {
        self.recorder = recorder
        self.liveInterval = liveInterval
    }

    /// `stalled` runs when a live clip gets no answer, before the next one is sent.
    func start(scope: Scope, keeping kept: OCKeptRecording? = nil, resolve: @escaping Resolve,
               transcribe: @escaping Transcribe, waitForModel: Bool = false,
               stalled: @escaping @MainActor () -> Void = {}) {
        guard phase == .idle, outcome == nil else { return }
        let id = UUID()
        active = id
        unfinished = nil
        dictation = OCLiveDictation()
        shownEnd = 0
        edits = 0
        phase = .checking
        let transcriber = Transcriber(resolve: resolve, transcribe: transcribe)
        let patience = liveInterval * 2
        operation = Task { [weak self] in
            do {
                // While the server reloads, its models are missing or the answer takes long. The words can wait for it, the owner can't.
                if waitForModel {
                    _ = try await transcriber.findModel()
                } else {
                    do { _ = try await Self.answer(within: patience) { try await transcriber.findModel() } } catch OCTranscriptionError.modelLoading {}
                }
                try Task.checkCancellation()
                guard let self, active == id else { return }
                phase = .preparing
                try await recorder.start(keeping: kept) { [weak self] result in
                    self?.recordingEnded(result, id: id, scope: scope, transcriber: transcriber)
                }
                if active == id, phase == .preparing {
                    phase = .recording
                    liveOperation = Task { [weak self] in
                        await self?.transcribeLive(id: id, scope: scope, transcriber: transcriber, stalled: stalled)
                    }
                }
            } catch {
                self?.fail(error, id: id, scope: scope)
            }
        }
    }

    func stop() {
        guard phase == .recording else { return }
        phase = .finishing
        stopLive()
        recorder.stop()
    }

    /// Finishes the dictation and marks its outcome to send. Returns true if nothing
    /// was recorded yet, so the draft can go as it is.
    func send() -> Bool {
        switch phase {
        case .idle: return false
        case .checking, .preparing:
            cancel()
            return true
        case .recording:
            sendsWhenDone = true
            stop()
        case .finishing, .transcribing:
            sendsWhenDone = true
        }
        return false
    }

    func cancel() {
        let wasBusy = active != nil
        clear()
        outcome = nil
        unfinished = nil
        if wasBusy { recorder.cancel() }
    }

    func clearOutcome() { outcome = nil }

    var canRetry: Bool { unfinished != nil && phase == .idle }

    /// Continues from the first passage that isn't transcribed.
    func retry() {
        guard canRetry, let unfinished else { return }
        let id = UUID()
        active = id
        outcome = nil
        unfinished.transcriber.missingSince = nil
        finish(unfinished, id: id)
    }

    /// Finishes a recording from an earlier run of the app, after the words that are already in the draft.
    /// Ends with no outcome if the server can't take it yet.
    func recover(_ pcm: Data, from restart: Int, shown: Int, scope: Scope, resolve: @escaping Resolve, transcribe: @escaping Transcribe) {
        guard phase == .idle, outcome == nil, unfinished == nil else { return }
        let id = UUID()
        active = id
        dictation = OCLiveDictation(from: restart)
        shownEnd = shown
        // The rest may be silence, which is no failure.
        edits = 1
        let transcriber = Transcriber(resolve: resolve, transcribe: transcribe)
        operation = Task { [weak self] in
            let found = (try? await transcriber.findModel()) != nil
            guard let self, active == id else { return }
            guard found || transcriber.missingSince != nil else {
                clear()
                onEnd?(nil)
                return
            }
            finish(Unfinished(scope: scope, transcriber: transcriber, recording: .init(pcm: pcm)), id: id)
        }
        phase = .transcribing
    }

    func discardUnfinished() { unfinished = nil }

    /// The owner changed the words in the draft, so those are settled. Everything
    /// recorded after them still follows.
    func continueAfterEdit() {
        guard active != nil || unfinished != nil else { return }
        edits += 1
        dictation = OCLiveDictation(from: shownEnd)
        pace.settling = nil
        stopPassage()
        live = nil
    }

    /// Stops waiting and keeps the recording for another try.
    func stopTranscribing() {
        if phase == .finishing {
            // Let the recorder return its audio, then keep it without starting transcription.
            stopAfterCapture = true
            return
        }
        guard phase == .transcribing, let id = active else { return }
        guard let unfinished else {
            // Recovery is still looking up the model. Its audio already lives on disk.
            clear()
            onEnd?(nil)
            return
        }
        complete(.failure("You stopped the transcription."), id: id, scope: unfinished.scope,
                 notice: unfinished.recording.issue?.errorDescription)
    }

    private func stopLive() {
        liveOperation?.cancel()
        stopPassage()
    }

    private func stopPassage() {
        passageOperation?.cancel()
        passageOperation = nil
        passage = nil
    }

    private func startPassage(_ clip: OCLiveDictation.Clip, wav: Data, id: UUID, transcriber: Transcriber) {
        passageOperation = Task { [weak self] in
            do {
                // Without an answer, the passage keeps its live words until another try.
                let words = try await transcriber.words(in: wav)
                guard !Task.isCancelled, let self, active == id, phase == .recording else { return }
                passage = (clip, words)
                passageFailures = 0
                passageRest = nil
                passageOperation = nil
            } catch {
                guard !Task.isCancelled, let self, active == id, phase == .recording else { return }
                passageFailures += 1
                let backoff = liveInterval * (2 * (1 << min(passageFailures - 1, 4)))
                passageRest = .now + backoff
                passageOperation = nil
            }
        }
    }

    /// Returns nil if there is no answer in time.
    private static func answer<T: Sendable>(within limit: Duration, _ request: @escaping @MainActor () async throws -> T) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await request() }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    /// Sends a live clip every half second without waiting for the last answer, because the way
    /// through the server can take far longer than the model. A slow link or model lowers the rate
    /// instead of building a queue. Whatever is left gets its pass after recording stops.
    private func transcribeLive(id: UUID, scope: Scope, transcriber: Transcriber, stalled: @escaping @MainActor () -> Void) async {
        pace = Pace(patience: liveInterval * 4)
        passageFailures = 0
        passageRest = nil
        await withDiscardingTaskGroup { clips in
            while !Task.isCancelled, active == id, phase == .recording {
                let next = ContinuousClock.now + liveInterval / 2
                if let passage {
                    _ = dictation.accept(passage.words, for: passage.clip)
                    self.passage = nil
                }
                let edit = edits
                let pcm = await recorder.capturedAudio(from: dictation.base)
                guard edit == edits else { continue }
                let passages = passageOperation == nil && passage == nil
                    && (passageRest.map { $0 <= .now } ?? true)
                guard pace.hasRoom,
                      let clip = dictation.next(in: pcm, passages: passages, settles: pace.settling == nil) else {
                    try? await Task.sleep(for: liveInterval / 10)
                    continue
                }
                let wav = OCVoiceWAV.file(pcm.subdata(in: clip.range))
                switch clip.kind {
                case .passage:
                    startPassage(clip, wav: wav, id: id, transcriber: transcriber)
                    continue
                case .settled: pace.settling = clip
                case .preview: pace.previews += 1
                }
                pace.sent(wav.count, limit: liveInterval)
                clips.addTask {
                    await self.transcribe(clip, wav: wav, edit: edit, id: id, scope: scope, transcriber: transcriber, stalled: stalled)
                }
                // Newer words don't wait until the ones before them are settled.
                if clip.kind == .preview { try? await Task.sleep(until: next) }
            }
        }
    }

    private func transcribe(_ clip: OCLiveDictation.Clip, wav: Data, edit: Int, id: UUID, scope: Scope,
                            transcriber: Transcriber, stalled: @MainActor () -> Void) async {
        defer {
            if active == id {
                if clip.kind == .preview { pace.previews -= 1 } else if edit == edits { pace.settling = nil }
            }
        }
        let sent = ContinuousClock.now
        do {
            // One request that never answers must not hold back every word after it.
            let words = try await Self.answer(within: pace.patience) { try await transcriber.words(in: wav) }
            guard !Task.isCancelled, active == id, phase == .recording else { return }
            guard let words else {
                // Clips sent before the last stall waited on the same connection.
                guard pace.stall.map({ sent > $0 }) ?? true else { return }
                pace.stalled()
                stalled()
                return
            }
            let turn = sent.duration(to: .now)
            pace.patience = max(liveInterval * 4, turn * 2)
            pace.answered(wav.count, after: turn)
            // A silent tail can surface settled words before it, but says nothing
            // about words already shown inside its own audio.
            let silentPreview = clip.kind == .preview && !words.contains(where: { !$0.isWhitespace })
            let end = clip.base + (silentPreview ? clip.range.lowerBound : clip.range.upperBound)
            // Answers can overtake each other. An older one never replaces newer words in the draft.
            guard edit == edits else { return }
            guard clip.kind == .preview else {
                _ = dictation.accept(words, for: clip)
                return
            }
            guard end >= shownEnd,
                  !silentPreview || end > shownEnd,
                  let preview = dictation.acceptPreview(words, for: clip), !silentPreview || !preview.text.isEmpty else { return }
            live = Live(scope: scope, text: preview.text)
            let shown = onLive?(preview.text, .init(end: end, restart: preview.restart, settled: preview.settled)) ?? true
            guard active == id else { return }
            if shown { shownEnd = end } else { continueAfterEdit() }
        } catch {
            // Live text is optional. Stopping still transcribes the
            // recording and reports a persistent problem.
            if active == id { pace.rest = .now + liveInterval * 2 }
        }
    }

    private func recordingEnded(_ result: Result<OCVoiceRecorder.Recording, Error>, id: UUID, scope: Scope, transcriber: Transcriber) {
        guard active == id, phase != .transcribing else { return }
        switch result {
        case let .failure(error):
            fail(error, id: id, scope: scope)
        case let .success(recording):
            stopLive()
            finish(Unfinished(scope: scope, transcriber: transcriber, recording: recording), id: id)
            if stopAfterCapture { stopTranscribing() }
        }
    }

    /// Transcribes what the live passes haven't finished. The recording is kept
    /// until that succeeds or the owner lets it go.
    private func finish(_ work: Unfinished, id: UUID) {
        unfinished = work
        let pcm = work.recording.pcm
        operation = Task { [weak self] in
            do {
                while let self, let clip = dictation.remaining(in: pcm.subdata(in: min(dictation.base, pcm.count)..<pcm.count)) {
                    let edit = edits
                    let range = dictation.base + clip.range.lowerBound..<dictation.base + clip.range.upperBound
                    let part = try await self.words(in: OCVoiceWAV.file(pcm.subdata(in: range)), for: work)
                    try Task.checkCancellation()
                    guard active == id else { return }
                    guard edit == edits else { continue }
                    _ = dictation.accept(part, for: clip)
                }
                guard let self, active == id else { return }
                unfinished = nil
                let transcript = dictation.text
                // After an edit, the draft may already hold everything that was said.
                guard !transcript.isEmpty || edits > 0 else { throw OCTranscriptionError.noSpeech }
                complete(.transcript(transcript), id: id, scope: work.scope, notice: work.recording.issue?.errorDescription)
            } catch {
                self?.fail(error, id: id, scope: work.scope, notice: work.recording.issue?.errorDescription)
            }
        }
        phase = .transcribing
    }

    /// Rides out a brief connection problem, and a server that reloads, before asking the owner to retry.
    private func words(in wav: Data, for work: Unfinished) async throws -> String {
        var attempt = 1
        while true {
            do {
                return try await work.transcriber.words(in: wav)
            } catch let error as OCTranscriptionError {
                switch error {
                case .modelLoading:
                    // Three minutes, about twice what a reload takes.
                    guard let since = work.transcriber.missingSince, since.duration(to: .now) < liveInterval * 180 else { throw error }
                    try await Task.sleep(for: liveInterval * 2)
                case .connection, .timedOut, .server(500...):
                    guard attempt < 3 else { throw error }
                    try await Task.sleep(for: liveInterval * attempt)
                    attempt += 1
                default: throw error
                }
            }
        }
    }

    private func fail(_ error: Error, id: UUID, scope: Scope, notice: String? = nil) {
        guard active == id else { return }
        if error is CancellationError, unfinished == nil {
            cancel()
            onEnd?(nil)
            return
        }
        let message = (error as? OCTranscriptionError)?.errorDescription
            ?? (error as? OCVoiceRecorder.Issue)?.errorDescription
            ?? "Dictation couldn’t finish. Try again."
        complete(.failure(message), id: id, scope: scope, notice: notice)
    }

    private func complete(_ result: Outcome.Result, id: UUID, scope: Scope, notice: String? = nil) {
        guard active == id else { return }
        var send = false
        if case .transcript = result { send = sendsWhenDone && notice == nil }
        clear()
        outcome = Outcome(id: id, scope: scope, result: result, notice: notice, send: send)
        onEnd?(outcome)
    }

    private func clear() {
        active = nil
        sendsWhenDone = false
        stopAfterCapture = false
        phase = .idle
        live = nil
        stopLive()
        liveOperation = nil
        operation?.cancel()
        operation = nil
    }
}
#endif

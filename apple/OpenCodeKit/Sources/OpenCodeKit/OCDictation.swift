#if os(iOS) || os(macOS)
import SwiftUI
#if os(iOS)
import UIKit
#endif

#if os(iOS)
/// Keeps the screen on while anything still uses the microphone.
@MainActor
enum OCScreenAwake {
    private static var users = Set<ObjectIdentifier>()

    static func keep(_ on: Bool, for user: AnyObject) {
        if on { users.insert(ObjectIdentifier(user)) } else { users.remove(ObjectIdentifier(user)) }
        UIApplication.shared.isIdleTimerDisabled = !users.isEmpty
    }
}
#endif

/// Shows that the microphone is on while the owner is outside the app, with a way to stop it.
@MainActor
public protocol OCMicrophoneSign: AnyObject {
    /// Call while the app is open, as soon as the microphone is on. `stop` runs when the owner
    /// presses Stop or takes the sign away. The microphone is never on after `limit`, so a sign
    /// that outlives the app stops claiming it. Returns the activity ID, if the system accepted it.
    func show(_ heading: String, detail: String, limit: Date?, stop: @escaping @MainActor () -> Void) -> String?
    /// Checks current system state, not whether a person can see the activity on their Lock Screen.
    func isActive(_ id: String) -> Bool
    /// Updates the detail on the existing sign, if it still belongs to this microphone use.
    func updateDetail(_ detail: String, for id: String)
    /// The microphone is off. `notice` stays for a while to say why.
    func hide(_ id: String, notice: String?)
}

public extension OCMicrophoneSign {
    func updateDetail(_ detail: String, for id: String) {}
}

/// Routes the system's Stop action to exactly one recording or call.
@MainActor
public final class OCMicrophoneStop {
    private var current: (id: String, action: @MainActor () -> Void)?

    public init() {}
    public func install(for id: String, action: @escaping @MainActor () -> Void) { current = (id, action) }
    public func clear(for id: String) { if current?.id == id { current = nil } }

    @discardableResult
    public func stop(_ id: String) -> Bool {
        guard let current, current.id == id else { return false }
        self.current = nil
        current.action()
        return true
    }
}

/// Says that the last words are still coming, above the message box they go into.
struct OCSlowDictation: View {
    var sending = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let message: LocalizedStringKey = sending
            ? "Sending when dictation finishes. Tap Stop transcribing to cancel."
            : "Still writing out your words. You don’t have to wait here."
        Text(message).font(.footnote).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("dictation.slow")
    }
}

/// One draft's dictation. The draft owns it, so the last words and the send can
/// finish in the right place after its view has gone.
@MainActor
@Observable
final class OCDictation {
    /// Where the words go. Holding it keeps the draft until they have arrived.
    struct Destination {
        let text: Binding<String>
        /// Returns false if this device couldn't store the draft.
        let save: @MainActor () -> Bool
        /// Sends the draft. Nil for an editor that may only collect text.
        let send: (@MainActor () async -> Bool)?
        /// Keeps the recording on this device until the words are saved here.
        var place: OCKeptRecording.Place?
        /// A busy or replaced draft can't take words, even when its binding still exists.
        var acceptsWords: @MainActor () -> Bool = { true }
        /// A best-effort short take may write only to the same draft that is still open.
        var acceptsQuietWords: @MainActor () -> Bool = { true }
        /// Chat can change underneath the final transcription. Take its message at Send, not on completion.
        var capture: (@MainActor () -> Submission)?

        @MainActor func write(_ words: String) -> Bool {
            guard acceptsWords() else { return false }
            text.wrappedValue = words
            return text.wrappedValue.utf8.elementsEqual(words.utf8)
        }
    }

    struct Submission {
        let text: String
        let submit: @MainActor (String) -> Bool
    }

    let control: OCDictationControl
    private(set) var issue: String?
    /// The owner chose Send. The draft goes once the last words are in it.
    private(set) var sending = false
    /// The server couldn't be reached, and Apple's on-device dictation can try the kept recording instead.
    private(set) var canRetryWithApple = false
    @ObservationIgnored var onSettled: (@MainActor () -> Void)?
    private(set) var delivery: Task<Void, Never>?
    @ObservationIgnored private var destination: Destination?
    @ObservationIgnored private var apple: OCDictationControl.Service?
    @ObservationIgnored private var submission: Submission?
    @ObservationIgnored private var sendSettled: (@MainActor () -> Void)?
    @ObservationIgnored private var words = OCLiveDraft()
    @ObservationIgnored private var kept: OCKeptRecording?
    @ObservationIgnored private var pendingPreview: OCDictationControl.LivePosition?
    @ObservationIgnored private var storingFinalWords = false
    private var finalWordsWaitingForSave = false
    @ObservationIgnored private var recovering = false
    /// The message boxes showing this draft. A closing one can go after its replacement arrives.
    private var boxes: Set<UUID> = []
    @ObservationIgnored private var sign: (any OCMicrophoneSign)?
    @ObservationIgnored private var signDetail = ""
    @ObservationIgnored private var signID: String?
    @ObservationIgnored private var onRecording: (@MainActor () -> Void)?
    /// The owner is outside the app, where no view saves the draft.
    @ObservationIgnored private var away = false
    /// The words arrived while no message box showed them.
    private(set) var arrivedUnseen = false
    /// The last words take longer than usual, so a small spinner alone would look stuck.
    private(set) var isSlow = false
    @ObservationIgnored private var slowness: Task<Void, Never>?
    /// Counts the times words reached the draft, so a box that shows it can bring them into view.
    private(set) var arrivals = 0

    #if os(iOS)
    @ObservationIgnored private var backgroundTime: OCBackgroundTime?
    #endif

    init(control: OCDictationControl? = nil) {
        self.control = control ?? OCDictationControl(recorder: OCVoiceRecorder())
        self.control.onPhase = { [weak self] in self?.phaseChanged($0) }
        self.control.reconcileBeforeFinalWords = { [weak self] in
            guard let self, sending, let destination else { return }
            edited(destination.text.wrappedValue)
        }
        self.control.onLive = { [weak self] in self?.show($0, at: $1) ?? true }
        self.control.onEnd = { [weak self] in self?.ended($0) }
        self.control.onNoSpeech = { [weak self] in self?.endKeeping(finished: true) }
    }

    var busy: Bool { control.phase != .idle }
    /// Send finishes a recording that has started. Before that it would send an empty draft.
    var canSend: Bool { !control.stopAfterCapture && [.recording, .finishing, .transcribing].contains(control.phase) }
    /// The microphone is on, or about to be.
    var listening: Bool { [.checking, .preparing, .recording].contains(control.phase) }
    /// The microphone is on, or still being handed back after a short Stop.
    var holdsMicrophone: Bool {
        listening || control.phase == .finishing || control.isReleasingMicrophone
    }
    var onScreen: Bool { !boxes.isEmpty }
    /// The draft must stay in memory: words, a message or a kept recording belong to it.
    var needsDraft: Bool { ownsDraft || control.isQuietTake || issue != nil }
    /// These words still belong to the editor that started the recording.
    var ownsDraft: Bool { busy || delivery != nil || control.canRetry || finalWordsWaitingForSave }
    var hasUnsavedPreview: Bool { pendingPreview != nil || finalWordsWaitingForSave }

    func start(scope: OCDictationControl.Scope, to destination: Destination,
               resolve: @escaping OCDictationControl.Resolve, transcribe: @escaping OCDictationControl.Transcribe,
               choice: OCDictationChoice? = nil, apple: OCDictationControl.Service? = nil,
               probe: OCDictationControl.Probe? = nil, stalled: @escaping @MainActor () -> Void = {}) {
        guard !busy, delivery == nil, destination.acceptsWords() else { return }
        if finalWordsWaitingForSave, !save() { return }
        discardQuietTake()
        if control.canRetry { return retry() }
        self.destination = destination
        self.apple = apple
        canRetryWithApple = false
        words = OCLiveDraft()
        sending = false
        issue = nil
        arrivedUnseen = false
        arrivals = 0
        recovering = false
        kept?.letGo()
        kept = destination.place.flatMap { OCKeptRecording.create(for: $0, dictation: choice) }
        pendingPreview = nil
        control.start(scope: scope, keeping: kept, resolve: resolve, transcribe: transcribe,
                      waitForModel: choice == .apple, probe: probe, stalled: stalled)
    }

    /// Finishes a dictation the app was closed during. Returns false if there is nothing to do here now.
    func recover(_ recording: OCKeptRecording, scope: OCDictationControl.Scope, to destination: Destination,
                 checkpoint: OCKeptRecording.Checkpoint? = nil,
                 resolve: @escaping OCDictationControl.Resolve, transcribe: @escaping OCDictationControl.Transcribe,
                 probe: OCDictationControl.Probe? = nil) -> Bool {
        let checkpoint = checkpoint?.recording == recording.id ? checkpoint : nil
        if checkpoint?.finished == true {
            recording.remove()
            return false
        }
        guard !needsDraft, destination.acceptsWords(), let (pcm, storedEnd, storedReplay) = recording.read() else { return false }
        let shown = checkpoint.map { max(0, min($0.shown, pcm.count)) / 2 * 2 } ?? storedEnd
        let replay = (checkpoint == nil ? storedReplay : checkpoint?.replay).flatMap {
            (0..<shown).contains($0.offset) && $0.offset.isMultiple(of: 2) ? $0 : nil
        }
        let draft = destination.text.wrappedValue
        // The provisional preview is still in the draft only when it wasn't edited. If it was,
        // those preview words are settled by the owner's edit and only the audio after them is new.
        let matchingTail = replay.flatMap { $0.tail?.matches(draft) == true ? $0 : nil }
        let restart = matchingTail?.offset ?? shown
        guard pcm.count > restart else {
            recording.remove()
            return false
        }
        recording.claim()
        kept = recording
        recovering = true
        apple = nil
        canRetryWithApple = false
        self.destination = destination
        words = OCLiveDraft()
        if let tail = matchingTail?.tail { words = tail }
        sending = false
        arrivedUnseen = false
        control.recover(pcm, from: restart, shown: shown, scope: scope, resolve: resolve, transcribe: transcribe,
                        probe: probe, onDevice: recording.dictation == .apple)
        return true
    }

    /// Finishes the dictation, then sends the draft. A pending editor action
    /// can clear itself before the editor sees the final state.
    func send(whenSettled: (@MainActor () -> Void)? = nil) {
        guard let destination, destination.send != nil || destination.capture != nil, busy, !sending, !control.stopAfterCapture else {
            whenSettled?()
            return
        }
        sendSettled = whenSettled
        submission = destination.capture?()
        sending = true
        // Nothing was recorded yet, so the draft goes as it is.
        if control.send() {
            endKeeping(finished: kept?.isKnownEmpty == true)
            deliver()
        }
    }

    /// Closing the message box doesn't end a dictation.
    func shows(_ visible: Bool, in box: UUID) {
        guard boxes.contains(box) != visible else { return }
        if visible { boxes.insert(box) } else { boxes.remove(box) }
        if boxes.isEmpty { discardQuietTake() }
        if visible, arrivedUnseen { arrivedUnseen = false }
    }

    /// Names this dictation outside the app. Call before the microphone is on. `onRecording` runs once it is.
    func announce(on sign: (any OCMicrophoneSign)?, into title: String, onRecording: (@MainActor () -> Void)? = nil) {
        self.sign = sign
        self.onRecording = onRecording
        signDetail = String(localized: "Into “\(title)”")
    }

    func ownsActivity(_ id: String) -> Bool { signID == id && sign?.isActive(id) == true }

    /// Continues outside the app only if the system still reports an active Stop control.
    func leaveApp() {
        away = true
        if let signID, sign?.isActive(signID) == true { save() } else { leave() }
    }

    func returnToApp() { away = false }

    /// The owner pressed Stop somewhere else. What was said still arrives.
    func leave() {
        switch control.phase {
        case .checking, .preparing: cancel()
        case .recording:
            control.stop()
            save()
        case .idle: discardQuietTake()
        case .finishing, .transcribing: break
        }
    }

    /// Follows the owner's edits. Correcting the dictated words keeps that version,
    /// and only what was said after them is added to it.
    func edited(_ text: String) {
        guard ownsDraft, !words.follow(text) else { return }
        words = OCLiveDraft()
        acceptEditedWords()
        control.continueAfterEdit()
    }

    /// Stops waiting for the last words. The recording stays, so nothing said is lost.
    func stopTranscribing() {
        if control.phase == .finishing {
            sending = false
            submission = nil
        }
        control.stopTranscribing()
    }

    /// Waits until the last words are in the draft, or couldn't be.
    func settled() async {
        while busy || control.isQuietTake || delivery != nil {
            // Stopping the microphone has no task to wait for.
            if control.phase == .transcribing, let task = control.operation { await task.value }
            else { try? await Task.sleep(for: .milliseconds(20)) }
        }
    }

    /// Leaves a recording that was already made for the next connection.
    func cancel() {
        submission = nil
        canRetryWithApple = false
        let recorded = recovering || delivery != nil || control.canRetry || finalWordsWaitingForSave || control.isQuietTake
            || [.recording, .finishing, .transcribing].contains(control.phase)
        // Closing the workspace can beat the composer’s deferred save.
        if hasUnsavedPreview { save() }
        endKeeping(finished: !recorded && kept?.isKnownEmpty == true)
        control.cancel()
        sending = false
        issue = nil
        settle()
    }

    func retry() {
        guard control.canRetry, destination?.acceptsWords() == true else { return }
        issue = nil
        canRetryWithApple = false
        control.retry()
    }

    /// Writes out the kept recording with Apple's on-device dictation instead of the server.
    func retryWithApple() {
        guard canRetryWithApple, control.canRetry, destination?.acceptsWords() == true, let apple else { return }
        do {
            if let kept { self.kept = try kept.choosingDeviceDictation() }
        } catch {
            issue = "This device couldn’t save the change to Apple dictation. Your recording is kept."
            return
        }
        issue = nil
        canRetryWithApple = false
        control.retry(using: apple, onDevice: true)
    }

    func dismissIssue() {
        guard !busy, issue != nil else { return }
        issue = nil
        settle()
    }

    func discardQuietTake() { control.discardQuietTake() }

    /// Sending an ordinary draft does not settle any still-untranscribed audio.
    func draftWasSent() {
        discardQuietTake()
        guard !ownsDraft, issue != nil else { return }
        issue = nil
        canRetryWithApple = false
        settle()
    }

    func discardRecording() {
        guard !busy, control.canRetry || issue != nil || finalWordsWaitingForSave else { return }
        issue = nil
        canRetryWithApple = false
        control.discardUnfinished()
        endKeeping(finished: true)
        settle()
    }

    /// Returns false if the draft was edited, so these words need another pass on their own.
    private func show(_ transcript: String, at position: OCDictationControl.LivePosition) -> Bool {
        guard let destination, !transcript.isEmpty || words.hasText else { return true }
        guard destination.acceptsWords() else { return false }
        guard let text = words.apply(transcript, to: destination.text.wrappedValue) else {
            words = OCLiveDraft()
            acceptEditedWords()
            return false
        }
        // A task draft can save inside its binding setter; an on-screen
        // conversation saves later. Give either one the matching audio boundary.
        if kept != nil { pendingPreview = position }
        guard destination.write(text) else {
            pendingPreview = nil
            return false
        }
        arrivals += 1
        // A message box on screen saves its own text.
        if !onScreen || away { save() }
        return true
    }

    /// A saved draft can skip these words when recovering the recording.
    /// Never advance the disk checkpoint for a preview that only reached memory.
    func draftWasSaved(_ checkpoint: OCKeptRecording.Checkpoint?) {
        guard let checkpoint, let kept, checkpoint.recording == kept.id else { return }
        if checkpoint.finished {
            if finalWordsWaitingForSave {
                endKeeping(finished: true)
                destination = nil
                apple = nil
                Task { [weak self] in self?.settle() }
            }
            return
        }
        kept.mark(shown: checkpoint.shown, replay: checkpoint.replay)
        if let destination, self.checkpoint(for: destination.text.wrappedValue) == checkpoint {
            pendingPreview = nil
        }
    }

    func checkpoint(for text: String) -> OCKeptRecording.Checkpoint? {
        guard let kept else { return nil }
        if storingFinalWords || finalWordsWaitingForSave {
            return .init(recording: kept.id, shown: 0, replay: nil, finished: true)
        }
        guard let position = pendingPreview, let destination, destination.acceptsWords(),
              text.utf8.elementsEqual(destination.text.wrappedValue.utf8) else { return nil }
        let replay = position.restart < position.end
            ? OCKeptRecording.Replay(offset: position.restart, tail: words.replacingTail(after: position.settled))
            : nil
        return .init(recording: kept.id, shown: position.end, replay: replay)
    }

    private func acceptEditedWords() {
        guard kept != nil, !recovering else { return }
        let end = control.shownEnd
        pendingPreview = .init(end: end, restart: end, settled: "")
    }

    @discardableResult
    private func save() -> Bool {
        guard let destination, destination.acceptsWords() else { return false }
        let checkpoint = checkpoint(for: destination.text.wrappedValue)
        guard destination.save() else { return false }
        draftWasSaved(checkpoint)
        return true
    }

    /// Keep both the recording and its link to the in-memory words until the
    /// next successful save, or let another run recover from the last checkpoint.
    private func waitForDraftSave() {
        finalWordsWaitingForSave = kept != nil
        pendingPreview = nil
    }

    private func endKeeping(finished: Bool) {
        if finished { kept?.remove() } else { kept?.letGo() }
        kept = nil
        pendingPreview = nil
        recovering = false
        finalWordsWaitingForSave = false
    }

    private func ended(_ outcome: OCDictationControl.Outcome?) {
        control.clearOutcome()
        sending = false
        canRetryWithApple = false
        if outcome?.send != true { submission = nil }
        guard let outcome, let destination else {
            endKeeping(finished: !recovering && !control.isReleasingMicrophone && kept?.isKnownEmpty == true)
            return settle()
        }
        if outcome.quiet {
            storingFinalWords = true
            if onScreen, destination.acceptsQuietWords(), case let .transcript(transcript) = outcome.result,
               let text = words.apply(transcript, to: destination.text.wrappedValue), destination.write(text) {
                arrivals += 1
                if save() { endKeeping(finished: true) } else { waitForDraftSave() }
            } else {
                endKeeping(finished: false)
            }
            storingFinalWords = false
            return settle()
        }
        switch outcome.result {
        case let .transcript(transcript):
            storingFinalWords = true
            defer { storingFinalWords = false }
            if submission != nil {
                // The draft in the box is still the message being sent: edits made after Send go with it.
                let current = destination.text.wrappedValue
                if transcript.isEmpty { return deliver(current) }
                if let text = words.apply(transcript, to: current) { return deliver(text) }
                // If the owner changed the target, don't append the full take
                // beside their edits or silently send the earlier preview.
                issue = "Your message wasn’t sent. Your draft and recording are kept."
                submission = nil
                endKeeping(finished: false)
                return settle()
            }
            let draft = destination.text.wrappedValue
            var fresh = OCLiveDraft()
            // If the draft changed underneath, repeated words are better than lost ones.
            let text = transcript.isEmpty ? nil : words.apply(transcript, to: draft) ?? fresh.apply(transcript, to: draft)
            if let text, !destination.write(text) {
                issue = "Couldn’t add the words to this draft. Your recording is kept."
                endKeeping(finished: false)
                return settle()
            }
            if text != nil {
                arrivals += 1
            }
            let saved = save()
            issue = outcome.notice.map { $0 + " Everything recorded before that is in your draft." }
            if saved { endKeeping(finished: true) }
            if outcome.send { return deliver() }
            if saved {
                arrivedUnseen = !onScreen
            } else {
                issue = [issue, "This device couldn’t save your draft. Your words are still in it while Unbound is open.",
                         kept == nil ? nil : "The recording is kept in case Unbound closes."]
                    .compactMap(\.self).joined(separator: " ")
                waitForDraftSave()
            }
        case let .failure(message):
            save()
            if !control.canRetry {
                // A draft save does not prove anything about an interrupted
                // capture that produced no transcript.
                endKeeping(finished: kept?.isKnownEmpty == true)
            }
            issue = [outcome.notice, message, words.hasText ? "The live text is still in your draft." : nil,
                     control.canRetry ? "Your recording is kept." : nil]
                .compactMap(\.self).joined(separator: " ")
            canRetryWithApple = control.canRetry && outcome.unreachable && apple != nil
        }
        settle()
    }

    private func deliver(_ text: String? = nil) {
        sending = false
        if let submission {
            self.submission = nil
            let sentText = text ?? destination?.text.wrappedValue ?? submission.text
            if destination?.acceptsWords() == true, submission.submit(sentText) {
                endKeeping(finished: true)
            } else {
                // Keep the final words, and anything the owner typed, in the draft.
                if let destination, destination.text.wrappedValue != sentText {
                    guard destination.write(sentText) else {
                        issue = "Your message wasn’t sent. Your draft and recording are kept."
                        endKeeping(finished: false)
                        return settle()
                    }
                    arrivals += 1
                }
                if save() { endKeeping(finished: true) } else { waitForDraftSave() }
                if !sentText.isEmpty || !(destination?.text.wrappedValue.isEmpty ?? true) {
                    issue = "Your message wasn’t sent."
                }
            }
            return settle()
        }
        guard let destination, let send = destination.send else { return settle() }
        delivery = Task {
            let sent = await send()
            delivery = nil
            // Still here only if the draft couldn't be saved.
            if sent { endKeeping(finished: true) } else { waitForDraftSave() }
            if !sent, !destination.text.wrappedValue.isEmpty {
                issue = "Your message wasn’t sent. It’s still in your draft."
            }
            settle()
        }
    }

    private func settle() {
        guard !busy, delivery == nil else { return }
        onRecording = nil
        if !control.canRetry, !finalWordsWaitingForSave {
            destination = nil
            apple = nil
        }
        #if os(iOS)
        backgroundTime?.end()
        backgroundTime = nil
        #endif
        let sendSettled = self.sendSettled
        self.sendSettled = nil
        sendSettled?()
        onSettled?()
    }

    private func phaseChanged(_ phase: OCDictationControl.Phase) {
        updateSign(phase)
        slowness?.cancel()
        isSlow = false
        if phase == .transcribing {
            slowness = Task { [weak self] in
                guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
                self?.isSlow = true
            }
        }
        #if os(iOS)
        // Auto-Lock would send the app to the background and end a long dictation.
        OCScreenAwake.keep(phase != .idle, for: self)
        // The last words and the send may finish after the owner leaves the app.
        if phase == .finishing || phase == .transcribing, backgroundTime == nil {
            backgroundTime = OCBackgroundTime("Finish dictation")
        }
        #endif
    }

    private func updateSign(_ phase: OCDictationControl.Phase) {
        if phase == .recording {
            onRecording?()
            onRecording = nil
            signID = sign?.show(String(localized: "Dictating"), detail: signDetail,
                                limit: Date.now + OCVoiceRecorder.maximumDuration + 60) { [weak self] in self?.leave() }
        } else if let signID {
            self.signID = nil
            // Only a recording that ended by itself goes straight to its last words.
            let cutShort = away && phase == .transcribing
            sign?.hide(signID, notice: cutShort ? String(localized: "Dictation stopped") : nil)
        }
    }
}
#endif

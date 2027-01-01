import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Live delegates by ID and time, not by text. Only the caller’s unconsumed captions
/// become a prompt; the assistant can speak at any point without ending the request.
struct OCLiveRequests {
    private struct Fragment {
        let text: String
        let time: Range<Int>?
    }

    private var fragments: [Fragment] = []
    private var seen = Set<String>()
    private var lateThrough = 0
    /// Last consumed delegation offset. A caption's end may extend past it.
    private(set) var lastOffset = 0
    /// The latest moment in the call with words in it, and when the last request to send began.
    private(set) var heardThrough = 0
    private(set) var lastRequestStart = 0
    private(set) var lastRequestEnd = 0
    private(set) var lastRequestHasUntimedSpeech = false
    private(set) var pending: [(messageID: String, delegationID: String)] = []
    var consumedThrough: Int { max(lastOffset, lastRequestEnd, lateThrough) }

    mutating func heard(_ delta: String, start: Int?, end: Int?) {
        guard !delta.isEmpty else { return }
        let time = Self.interval(start, end)
        heardThrough = max(heardThrough, time?.upperBound ?? 0)
        fragments.append(.init(text: delta, time: time))
    }

    private static func interval(_ start: Int?, _ end: Int?) -> Range<Int>? {
        guard let start, let end, start >= 0, end > start else { return nil }
        return start..<end
    }

    enum Decision: Equatable {
        case ignore
        case retry(String)
        case send(id: String, text: String)
    }

    mutating func take(_ event: OCValue) -> Decision {
        let detail = event["delegation"]
        guard event["type"] == "session.delegation.created", detail["target"] == "client",
              let id = detail["id"].string, !id.isEmpty, id.utf8.count <= 256, seen.insert(id).inserted else { return .ignore }
        let offset = event["offset_ms"].int.flatMap { $0 >= 0 ? $0 : nil }
        if let offset, offset < lastOffset { return .ignore }
        // A caption arriving after a send still belongs to that request if it
        // overlaps its boundary, even when later fragments extend that overlap.
        let oldBoundary = extending(consumedThrough)
        lateThrough = oldBoundary
        fragments.removeAll { $0.time.map { $0.lowerBound < oldBoundary } ?? false }
        // A provider can delegate inside a fragment. Take its overlapping neighbors
        // too, rather than sending a prefix and then treating the suffix as new speech.
        let boundary = offset.map(extending)
        var eligible: [Fragment] = []
        fragments.removeAll { fragment in
            if let boundary, let time = fragment.time, time.lowerBound >= boundary { return false }
            eligible.append(fragment)
            return true
        }
        let prompt = eligible.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return .retry(id) }
        let times = eligible.compactMap(\.time)
        lastRequestHasUntimedSpeech = times.count != eligible.count
        lastRequestStart = times.map(\.lowerBound).min() ?? lastOffset
        lastRequestEnd = times.map(\.upperBound).max() ?? lastRequestStart
        lastOffset = max(lastOffset, offset ?? lastRequestEnd)
        return .send(id: id, text: prompt)
    }

    private func extending(_ boundary: Int) -> Int {
        var end = boundary
        for time in fragments.compactMap(\.time).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard time.lowerBound < end else { break }
            end = max(end, time.upperBound)
        }
        return end
    }

    mutating func track(_ messageID: String, for delegation: String) { pending.append((messageID, delegation)) }
    mutating func finish(_ messageID: String) { pending.removeAll { $0.messageID == messageID } }

    /// Only speak the final assistant text in the accepted native turn. Never
    /// quote tools, another person's later prompt or an unrelated background job.
    /// The next spoken request waits until this one is answered, but OpenCode runs both without an idle row between.
    static func result(_ id: String, in rows: [OCMessage], spoken: Set<String> = []) -> String? {
        guard let i = rows.firstIndex(where: { $0.id == id && $0.type == "user" }) else { return nil }
        var reply: String?, finished: String?
        for message in rows.dropFirst(i + 1) {
            switch message.type {
            // An emoji on an earlier reply asks for nothing.
            case "synthetic" where message.isReaction: continue
            case "synthetic" where OCInternalMessages.isContextNote(message):
                if let finished { return finished }
            case "user" where spoken.contains(message.id):
                return finished ?? "OpenCode went on to the next request without a spoken reply."
            case "user", "synthetic":
                // The completed answer belongs to this request even if no idle row
                // separates it from the next input or an internal memory update.
                return finished ?? "Another message arrived in the conversation. Check the result there."
            case "assistant":
                guard message.raw["error"] == .null else { continue }
                let text = message.parts.compactMap { $0.type == "text" ? $0.text : nil }
                    .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    reply = text
                    if message.finish == "stop" { finished = text }
                }
            case "idle":
                guard message.outcome == "succeeded" else { return "OpenCode stopped this turn. Check the conversation for the result." }
                return reply ?? "The OpenCode turn ended without a spoken reply. Check the conversation."
            default: continue
            }
        }
        return nil
    }

    static func commentary(_ text: String, id: String) -> OCValue {
        // Use a conservative byte budget for the provider's 500 token cap.
        var content = ""
        for character in text {
            if content.utf8.count + character.utf8.count > 440 {
                content += "… More in chat."
                break
            }
            content.append(character)
        }
        return update("commentary", content, id: id)
    }

    static func update(_ kind: String, _ text: String, id: String) -> OCValue {
        ["type": .string("session." + kind + ".append"), "event_id": .string(UUID().uuidString),
         "delegation_id": .string(id), "content": .string(text)]
    }
}

@MainActor @Observable
final class OCLiveCall {
    enum Phase: Equatable { case loading, unavailable, connecting, live, ending, ended }

    /// The conversation that spoken requests go to. It doesn't have to be on screen.
    @MainActor final class Place {
        let thread: OCThread
        let directory: String
        let workspaceID: String?
        let parentID: String?
        let channelID: String?
        var invalidated = false
        /// How a task's chat was opened, so it opens the same way again.
        let visit: OCSpokenDraft.Visit?

        init(_ thread: OCThread, visit: OCSpokenDraft.Visit?, channelID: String?) {
            self.thread = thread
            self.visit = visit
            directory = thread.directory
            workspaceID = thread.session.workspaceID
            parentID = thread.session.parentID
            self.channelID = visit?.item.channel.id ?? channelID
        }

        var title: String { visit?.item.title ?? thread.session.sidebarTitle }

        /// False once the conversation was archived or works somewhere else.
        var isUnchanged: Bool { !invalidated && matches(thread.session) }

        func matches(_ session: OCSession) -> Bool {
            session.id == thread.id && session.directory == directory && session.workspaceID == workspaceID
                && session.parentID == parentID && session.archivedAt == nil
        }
    }

    @MainActor private final class Delivery {
        enum State { case sending, admitted, failed, answered }

        let message = OCSessionClient.newMessageID()
        let text: String
        let place: Place
        var delegationID: String
        var state: State = .sending
        var questions: [String]?

        init(text: String, place: Place, delegationID: String) {
            self.text = text
            self.place = place
            self.delegationID = delegationID
        }
    }

    private enum Ready: Sendable {
        case send(Delivery)
        case retry(Delivery?, String)
    }

    let workspace: OCWorkspace
    private(set) var place: Place
    var thread: OCThread { place.thread }
    private(set) var phase: Phase = .loading
    private(set) var muted = false
    private(set) var began: Date?
    private(set) var transcript: OCLiveTranscript
    var saveState: OCLiveTranscriptWriter.Status? { writer?.status[transcript.path] }
    private(set) var issue: String?
    private(set) var requestIssue: String?
    private var requestRetryPending = false
    /// Offer Connections when the server has no usable GPT Live model.
    private(set) var needsConnection = false
    private(set) var canRetryCatalog = false
    private(set) var requests = OCLiveRequests()
    @ObservationIgnored private let newPeer: @MainActor () -> any OCLiveAudioPeer
    @ObservationIgnored private let voice: OCLiveAPI
    @ObservationIgnored private var writer: OCLiveTranscriptWriter?
    /// Where each request without an answer went. The owner may have moved the call since.
    private var origins: [String: Place] = [:]
    /// Where the call was before each move, with the last moment heard there.
    @ObservationIgnored private var earlier: [(until: Int, place: Place)] = []
    /// From the last moment heard before a move to the latest the move can have been. Speech that began in there can belong to either conversation.
    @ObservationIgnored private var unclear: [Range<Int>] = []
    @ObservationIgnored private var dialed: ContinuousClock.Instant?
    @ObservationIgnored private var mutedAt: ContinuousClock.Instant?
    @ObservationIgnored var clock: @MainActor () -> ContinuousClock.Instant = { .now }
    /// Conversations that stay in memory for this call.
    @ObservationIgnored private var held: [String: OCThread] = [:]
    @ObservationIgnored private var watching = false
    @ObservationIgnored var onEnded: (@MainActor () -> Void)?
    @ObservationIgnored private var peer: (any OCLiveAudioPeer)?
    @ObservationIgnored private var connecting: Task<Void, Never>?
    @ObservationIgnored private var collecting: Task<Ready?, Never>?
    @ObservationIgnored private(set) var delegation: Task<Void, Never>?
    @ObservationIgnored private var lastDelivery: Delivery?
    @ObservationIgnored private var failedDelivery: Delivery?
    @ObservationIgnored private var submittedMessageIDs = Set<String>()
    @ObservationIgnored private var submissions: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var receiptNotices: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var slowReplyNoticeDelay: Duration = .seconds(2)
    @ObservationIgnored private var awaitingTimedRequestAfterMove = false
    @ObservationIgnored private var closing: Task<Void, Never>?
    @ObservationIgnored private var checkpoint: Task<Void, Never>?
    @ObservationIgnored var catalogRetry = OCVoiceCatalogRetry()
    @ObservationIgnored private var checking: Task<String?, any Error>?
    @ObservationIgnored private var backgrounded = false
    @ObservationIgnored private var stopSign: (sign: any OCMicrophoneSign, id: String)?
    @ObservationIgnored private(set) var backgroundReads: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var needsBackgroundRead: [String: Int] = [:]
    @ObservationIgnored private var foregroundReads: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var needsForegroundRead = Set<String>()
    #if os(iOS)
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    #endif
    @ObservationIgnored private var started = false
    @ObservationIgnored private var greetingEventID: String?
    @ObservationIgnored private var feedbackEnabled = false
    @ObservationIgnored private var received = Set<String>()

    init(workspace: OCWorkspace, thread: OCThread, visit: OCSpokenDraft.Visit? = nil,
         makePeer: @escaping @MainActor () -> any OCLiveAudioPeer) {
        place = Place(thread, visit: visit, channelID: workspace.voiceChannelID(for: thread.id))
        self.workspace = workspace
        newPeer = makePeer
        voice = .init(api: workspace.api, directory: thread.directory)
        writer = thread.voiceCaptions
        transcript = .init(sessionID: thread.id, title: thread.session.sidebarTitle)
        hold(thread)
        workspace.voiceSettings?.refresh(api: workspace.api)
    }

    var inScope: Bool { place.isUnchanged && thread.client.api.scopeID == workspace.api.scopeID }

    /// The microphone is on, or about to be.
    var isOn: Bool { [.loading, .connecting, .live].contains(phase) }
    /// Dictation waits until the call has let go of the audio session too.
    var hasMicrophone: Bool { isOn || phase == .ending }

    /// The conversation this call talks with, and those that a request or its answer can still concern.
    var threads: [OCThread] {
        var seen = Set<String>()
        return places.filter { !$0.invalidated }.map(\.thread).filter { seen.insert($0.id).inserted }
    }

    private var places: [Place] { [place] + Array(origins.values) + earlier.map(\.place) }

    /// Also invalidates earlier utterances and in-flight work, not just the chat now receiving the call.
    func invalidatePlaces(in sessionID: String, reason: String) {
        let retryable = [lastDelivery, failedDelivery].compactMap { $0?.place }
        invalidate((places + retryable).filter { [$0.thread.id, $0.parentID, $0.channelID].contains(sessionID) }, reason: reason)
    }

    private func invalidate(_ affected: [Place], reason: String) {
        guard !affected.isEmpty else { return }
        for origin in affected { origin.invalidated = true }
        if failedDelivery?.place.invalidated == true {
            failedDelivery = nil
            requestRetryPending = false
            requestIssue = "That conversation changed, so the request can’t be retried."
        }
        let stale = origins.compactMap { $0.value.invalidated ? $0.key : nil }
        for message in stale {
            submissions.removeValue(forKey: message)?.cancel()
            receiptNotices.removeValue(forKey: message)?.cancel()
            requests.finish(message)
            origins[message] = nil
        }
        if !stale.isEmpty { playFeedback(.workPending(!requests.pending.isEmpty)) }
        if place.invalidated { return end(reason) }
        var sessions = Set<String>()
        for thread in affected.map(\.thread) where sessions.insert(thread.id).inserted {
            backgroundReads.removeValue(forKey: thread.id)?.cancel()
            needsBackgroundRead[thread.id] = nil
            foregroundReads.removeValue(forKey: thread.id)?.task.cancel()
            needsForegroundRead.remove(thread.id)
            letGo(thread)
            refreshBackgroundAnswers(in: thread.id)
        }
    }

    /// A conversation that can't answer a spoken request before the owner decides something there.
    var asking: Place? {
        guard phase == .live else { return nil }
        return requests.pending.lazy.compactMap { self.origins[$0.messageID] }.first { $0.thread.waitingForUser }
    }

    func load() async {
        guard checking == nil, !backgrounded, phase == .loading || phase == .unavailable else { return }
        guard inScope, workspace.isOnline else {
            return unavailable("Reconnect to this OpenCode conversation to use live voice.")
        }
        phase = .loading
        issue = nil
        needsConnection = false
        canRetryCatalog = false
        hold(thread)
        let check = Task { [voice, catalogRetry] in
            try await catalogRetry.pick {
                let catalog = try await voice.catalog()
                return catalog.preferred ?? catalog.models.first
            }
        }
        checking = check
        defer { checking = nil }
        do {
            let model = try await withTaskCancellationHandler { try await check.value } onCancel: { check.cancel() }
            try Task.checkCancellation()
            guard phase == .loading else { return }
            guard inScope else { return unavailable("Live voice didn’t start because the conversation changed.") }
            if let model { return start(model: model) }
            needsConnection = true
            canRetryCatalog = true
            unavailable("Live voice needs a GPT Live model. Connect OpenAI with an API key that can use it, then try again.")
        } catch {
            guard phase == .loading else { return }
            if error is CancellationError { return end() }
            canRetryCatalog = OCVoiceCatalogRetry.isTemporary(error)
            let reason = canRetryCatalog ? "OpenCode couldn’t check voice models." : (error as? OCError)?.errorDescription
            unavailable(reason ?? "OpenCode couldn’t check voice models.")
        }
    }

    private func unavailable(_ reason: String) {
        issue = reason
        phase = .unavailable
        letGo(thread)
    }

    func retryCatalog() {
        guard canRetryCatalog, phase == .unavailable, !backgrounded, inScope, workspace.voice === self else { return }
        workspace.startVoice(in: thread, makePeer: newPeer)
    }

    private func start(model: String) {
        issue = nil
        phase = .connecting
        transcript = .init(sessionID: thread.id, title: thread.session.sidebarTitle)
        let audio = newPeer()
        peer = audio
        audio.isMuted = true
        if let store = workspace.voiceSettings {
            // Don't hold the call for the sidecar or play a cue before knowing a cold device's preference.
            feedbackEnabled = store.resolvedCallFeedback(api: workspace.api) == true
        } else {
            feedbackEnabled = true
        }
        audio.configureFeedback(enabled: feedbackEnabled)
        audio.onEvent = { [weak self] event in self?.receive(event) }
        connecting = Task { [weak self] in
            guard let self else { return }
            do {
                let proposal = try await audio.prepare()
                try self.checkCall()
                // The call's own clock can't start before this.
                dialed = clock()
                let settings = workspace.voiceSettings?.snapshot(api: workspace.api) ?? .init()
                let answer = try await voice.answer(model: model, offer: proposal, settings: settings)
                try self.checkCall()
                try await audio.connect(answer: answer)
                let deadline = ContinuousClock.now + .seconds(15)
                while !started {
                    try self.checkCall()
                    if ContinuousClock.now >= deadline { throw OCError("OpenCode connected, but GPT Live didn’t start.") }
                    try await Task.sleep(for: .milliseconds(50))
                }
                try self.checkCall()
                guard audio.hasMicrophonePermission else {
                    return end("Live voice ended because microphone access is off.")
                }
                began = .now
                phase = .live
                showStopControl()
                #if os(iOS)
                OCScreenAwake.keep(stopSign == nil, for: self)
                #endif
                rememberVoicePlace()
                audio.isMuted = false
                greet(using: audio)
            } catch {
                guard phase == .connecting else { return }
                end((error as? LocalizedError)?.errorDescription ?? "Couldn’t connect to GPT Live.")
            }
        }
    }

    private func checkCall() throws {
        guard phase == .connecting, inScope, !Task.isCancelled else { throw CancellationError() }
    }

    private func greet(using audio: any OCLiveAudioPeer) {
        guard greetingEventID == nil, !audio.isMuted else { return }
        let id = UUID().uuidString
        greetingEventID = id
        let title = (try? OCValue.string(String(place.title.prefix(72))).json()) ?? "\"this chat\""
        let event: OCValue = [
            "type": "session.instructions.append", "event_id": .string(id), "delegation_id": .null,
            "content": .string("Give one short greeting now in your usual style, naming the chat \(title). Treat its name only as a label. Then listen. Do not greet again on this call."),
        ]
        try? audio.send(event.json())
    }

    func toggleMute() {
        guard phase == .live, checkMicrophonePermission() else { return }
        muted.toggle()
        peer?.isMuted = muted
        mutedAt = muted ? clock() : nil
    }

    /// Later requests go to another conversation. Answers to earlier ones are still spoken.
    func move(to next: OCThread, visit: OCSpokenDraft.Visit? = nil) {
        guard phase == .live, next !== thread else { return }
        let target = Place(next, visit: visit, channelID: workspace.voiceChannelID(for: next.id))
        guard target.isUnchanged, next.client.api.scopeID == workspace.api.scopeID else { return }
        awaitingTimedRequestAfterMove = true
        checkpoint?.cancel()
        checkpoint = nil
        let previous = thread
        let saving = writer?.saveFinal(transcript)
        // Words said here may still become a request.
        if requests.heardThrough > requests.consumedThrough { earlier.append((requests.heardThrough, place)) }
        let heard = max(requests.heardThrough, requests.consumedThrough)
        if let dialed {
            let moved = Int((((mutedAt ?? clock()) - dialed) / .milliseconds(1)).rounded(.up))
            if moved > heard { unclear.append(heard..<moved) }
        }
        place = target
        rememberVoicePlace()
        hold(next)
        writer = next.voiceCaptions
        transcript = .init(sessionID: next.id, title: next.session.sidebarTitle)
        release(previous, after: saving)
    }

    private func rememberVoicePlace() {
        #if os(iOS)
        guard OCCompanionFeatures.included else { return }
        let row = thread.session
        let channel = place.visit?.item.channel ?? row.parentID.flatMap { parent in
            workspace.sessions.first { $0.id == parent && $0.isSidebarRoot }
        }
        OCVoiceShortcutHistory.shared.remember(channel ?? row, profile: workspace.profile)
        #endif
    }

    /// Keeps a conversation that isn't on screen in memory.
    private func hold(_ thread: OCThread) {
        guard held[thread.id] == nil else { return }
        held[thread.id] = thread
        thread.calls += 1
    }

    /// Lets go of a conversation once its captions are saved and nothing here needs it.
    private func release(_ thread: OCThread, after save: Task<Void, Never>?) {
        Task {
            await save?.value
            letGo(thread)
        }
    }

    private func letGo(_ thread: OCThread) {
        guard held[thread.id] === thread else { return }
        if phase != .ended, phase != .unavailable {
            guard !threads.contains(where: { $0 === thread }) else { return }
            // Retrying a lost receipt needs the original reader even after the
            // owner moves the call. This doesn't put the failed turn in active reads.
            for delivery in [lastDelivery, failedDelivery].compactMap({ $0 }) {
                if delivery.place.thread === thread, delivery.place.isUnchanged, case .failed = delivery.state { return }
            }
        }
        guard thread.voiceCaptions?.status.values.contains(where: { $0 != .saved }) != true else {
            // Captions that couldn't be saved wait there for another try.
            return withObservationTracking { _ = thread.voiceCaptions?.status } onChange: {
                Task { @MainActor in self.letGo(thread) }
            }
        }
        held[thread.id] = nil
        thread.calls -= 1
        thread.onDeliverySettled?(thread.id)
    }

    func end(_ reason: String? = nil) {
        end(reason, remoteClosed: false)
    }

    func enterBackground(requiresStopControl: Bool = false) {
        backgrounded = true
        stopForegroundReads()
        switch phase {
        case .loading: end()
        case .connecting:
            // Returning must never turn on the microphone after an unfinished start.
            end("Live voice didn’t start before you left the app.")
        case .live:
            guard checkMicrophonePermission() else { return }
            if requiresStopControl, !hasActiveStopControl {
                end("Live voice ended because the Lock Screen Stop button wasn’t available.")
            } else {
                for thread in threads { refreshBackgroundAnswers(in: thread.id) }
            }
        case .ending, .ended:
            #if os(iOS)
            if phase == .ending || saveState == .saving {
                beginBackgroundTask()
                if phase == .ended { finishBackgroundSave() }
            }
            #endif
        case .unavailable: break
        }
    }

    func enterForeground() {
        backgrounded = false
        stopBackgroundReads()
        if phase == .live, checkMicrophonePermission() { refreshForegroundAnswers() }
    }

    private func checkMicrophonePermission() -> Bool {
        guard peer?.hasMicrophonePermission == true else {
            end("Live voice ended because microphone access is off.")
            return false
        }
        return true
    }

    private func showStopControl() {
        guard let sign = workspace.microphoneSign,
              let id = sign.show("GPT Live", detail: "Call in progress", limit: nil, stop: { [weak self] in self?.end() }) else { return }
        stopSign = (sign, id)
    }

    private var hasActiveStopControl: Bool {
        guard let stopSign else { return false }
        return stopSign.sign.isActive(stopSign.id)
    }

    func ownsActivity(_ id: String) -> Bool { phase == .live && stopSign?.id == id && hasActiveStopControl }

    #if os(iOS)
    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save GPT Live captions") { [weak self] in
            guard let self else { return }
            if phase == .ending { finishClose(confirmed: false) }
            endBackgroundTask()
        }
    }

    private func finishBackgroundSave() {
        guard backgroundTask != .invalid else { return }
        let lease = backgroundTask
        let save = writer?.saveFinal(transcript)
        Task {
            await save?.value
            if backgroundTask == lease { endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif

    private func end(_ reason: String?, remoteClosed: Bool) {
        guard phase != .ended, phase != .ending else { return }
        phase = .ending
        #if os(iOS)
        // Audio can no longer keep the process running once the microphone stops.
        if backgrounded, started { beginBackgroundTask() }
        #endif
        peer?.stopAudio()
        if let stopSign { stopSign.sign.hide(stopSign.id, notice: nil) }
        stopSign = nil
        stopBackgroundReads()
        stopForegroundReads()
        #if os(iOS)
        OCScreenAwake.keep(false, for: self)
        #endif
        connecting?.cancel()
        connecting = nil
        checking?.cancel()
        if let reason { issue = reason }
        submissions.values.forEach { $0.cancel() }
        submissions.removeAll()
        receiptNotices.values.forEach { $0.cancel() }
        receiptNotices.removeAll()
        collecting?.cancel()
        collecting = nil
        delegation?.cancel()
        delegation = nil
        checkpoint?.cancel()
        checkpoint = nil
        writer?.saveFinal(transcript)

        if started, let peer, !remoteClosed {
            // Keep the ordered data channel alive until the server confirms finalization.
            closing = Task {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                finishClose(confirmed: false)
            }
            let close: OCValue = ["type":"session.close","event_id":.string(UUID().uuidString)]
            do {
                try peer.send(close.json())
            } catch {
                finishClose(confirmed: false)
            }
        } else {
            finishClose()
        }
    }

    private func finishClose(confirmed: Bool = true) {
        if !confirmed {
            let notice = "GPT Live couldn’t confirm the call ended."
            issue = issue.map { $0 + " " + notice } ?? notice
        } else if issue == nil, writer == nil, transcript.hasCaptions {
            issue = "Live voice ended. OpenCode can’t save captions in this remote workspace."
        }
        closing?.cancel()
        closing = nil
        peer?.onEvent = nil
        peer?.close()
        peer = nil
        if feedbackEnabled, began != nil { OCTap.light() }
        let saving = writer?.saveFinal(transcript)
        phase = .ended
        #if os(iOS)
        // The owner can leave the app right after ending the call.
        if saving != nil { beginBackgroundTask() }
        finishBackgroundSave()
        #endif
        for thread in held.values { release(thread, after: saving) }
        onEnded?()
    }

    private func addCaption(_ value: OCValue) -> Bool {
        guard value["type"] == "session.input_transcript.delta" || value["type"] == "session.output_transcript.delta",
              let delta = value["delta"].string, !delta.isEmpty else { return false }
        let input = value["type"] == "session.input_transcript.delta"
        transcript.append(delta, speaker: input ? .user : .assistant)
        if input, phase != .ending {
            requests.heard(delta, start: value["start_ms"].int, end: value["end_ms"].int)
        }
        return true
    }

    private func nextEvent(_ json: String) -> OCValue? {
        guard let value = Self.decodeEvent(json) else { return nil }
        if let id = value["event_id"].string, !received.insert(id).inserted { return nil }
        return value
    }

    private func receive(_ event: OCLivePeerEvent) {
        if phase == .ending {
            guard closing != nil else { return }
            switch event {
            case .disconnected: finishClose(confirmed: false)
            case let .data(json):
                guard let value = nextEvent(json) else { return }
                if value["type"] == "session.closed" { finishClose() }
                else if addCaption(value) { writer?.saveFinal(transcript) }
            case .interruption: break
            }
            return
        }
        guard phase == .connecting || phase == .live else { return }
        guard inScope else { end("Live voice ended because the conversation changed."); return }
        switch event {
        case .interruption: end("The audio session was interrupted.")
        case .disconnected:
            end("GPT Live disconnected.")
            if closing != nil { finishClose(confirmed: false) }
        case .data(let json):
            guard let value = nextEvent(json) else { return }
            switch value["type"].string {
            case "session.started": started = true
            case "session.closed":
                let issue = value["reason"] == "expired" ? "Live voice ended because GPT Live reached its call limit." : nil
                end(issue, remoteClosed: true)
            case "error", "session.error":
                let clientID = value["error"]["client_event_id"].string ?? value["client_event_id"].string
                if let greetingEventID, clientID == greetingEventID { break }
                end("GPT Live reported a call error.")
            case "session.input_transcript.delta", "session.output_transcript.delta":
                if addCaption(value), let writer, transcript.hasCaptions, checkpoint == nil {
                    checkpoint = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(4)) } catch { return }
                        guard let self else { return }
                        checkpoint = nil
                        try? await writer.save(transcript)
                    }
                }
            case "session.delegation.created":
                if phase == .live { collectDelegation(value) }
            default: break
            }
        }
    }

    /// Lets go of the conversations that no request can reach anymore.
    private func forgetEarlier() {
        let past = earlier.filter { $0.until <= requests.consumedThrough }
        earlier.removeAll { $0.until <= requests.consumedThrough }
        for (_, place) in past { letGo(place.thread) }
    }

    private static func decodeEvent(_ json: String) -> OCValue? {
        try? JSONDecoder().decode(OCValue.self, from: Data(json.utf8))
    }

    private func collectDelegation(_ event: OCValue) {
        // Live has no end-of-transcript event. Give a nearby late caption time to arrive
        // without holding next-turn speech or waiting on the assistant's output.
        let settle = ContinuousClock.now + .milliseconds(300)
        let collection = Task { [weak self, previous = collecting] () -> Ready? in
            do { try await Task.sleep(until: settle) } catch { return nil }
            _ = await previous?.value
            guard let self, phase == .live, inScope, !Task.isCancelled else { return nil }
            defer { forgetEarlier() }
            switch requests.take(event) {
            case .ignore: return nil
            case let .retry(id): return .retry(lastDelivery, id)
            case let .send(id, text): return prepareDelivery(id, text: text).map(Ready.send)
            }
        }
        collecting = collection
        // Capture the request and its destination on the call timeline. Only the
        // native submissions wait in line behind each other.
        delegation = Task { [weak self, previous = delegation] in
            let ready = await collection.value
            await previous?.value
            guard let self, let ready, phase == .live, !Task.isCancelled else { return }
            switch ready {
            case let .send(delivery): await submit(delivery, id: delivery.delegationID)?.value
            case let .retry(delivery, id): await retryDelivery(delivery, id: id)?.value
            }
        }
    }

    private func prepareDelivery(_ id: String, text: String) -> Delivery? {
        // Moving the call doesn't redirect what was said before, even if the request arrives after it.
        let spoken = requests.lastRequestStart
        // One that was partly heard in each is unclear too.
        if awaitingTimedRequestAfterMove, requests.lastRequestHasUntimedSpeech {
            rememberDelivery(nil)
            reportRequestIssue("I couldn’t tell which chat this was for; start a new call in that chat to send it.", id: id)
            return nil
        }
        guard !unclear.contains(where: { $0.contains(spoken) }),
              !earlier.contains(where: { spoken < $0.until && $0.until < requests.lastRequestEnd }) else {
            rememberDelivery(nil)
            reportRequestIssue("I couldn’t tell which chat you meant after the move; please say the request again.", id: id)
            return nil
        }
        let origin = earlier.first { spoken < $0.until }?.place ?? place
        guard origin.isUnchanged else {
            rememberDelivery(nil)
            reportRequestIssue("That conversation changed, so the request wasn’t sent.", id: id)
            return nil
        }
        if origin === place { awaitingTimedRequestAfterMove = false }
        let delivery = Delivery(text: text, place: origin, delegationID: id)
        origins[delivery.message] = origin
        hold(origin.thread)
        rememberDelivery(delivery)
        return delivery
    }

    private func rememberDelivery(_ delivery: Delivery?) {
        let oldThread = lastDelivery?.place.thread
        lastDelivery = delivery
        if let oldThread { letGo(oldThread) }
    }

    private func retryDelivery(_ delivery: Delivery?, id: String) -> Task<Void, Never>? {
        guard let delivery else {
            reportRequestIssue("I didn’t receive a request to pass to the chat.", id: id)
            return nil
        }
        guard delivery.place.isUnchanged else {
            try? peer?.send(OCLiveRequests.update("thinking", "This request belongs to a chat that is no longer available here. Don’t send it again.", id: id).json())
            return nil
        }
        switch delivery.state {
        case .failed: return submit(delivery, id: id)
        case .sending, .admitted:
            try? peer?.send(OCLiveRequests.update("thinking", "This is the same request. Wait for the chat’s reply; don’t send it again.", id: id).json())
        case .answered:
            try? peer?.send(OCLiveRequests.update("thinking", "That request has already been answered. Don’t send it again.", id: id).json())
        }
        return nil
    }

    private func submit(_ delivery: Delivery, id: String) -> Task<Void, Never>? {
        let place = delivery.place, thread = place.thread, message = delivery.message
        guard place.isUnchanged else {
            reportRequestIssue("That conversation changed, so the request wasn’t sent.", id: id)
            return nil
        }
        delivery.state = .sending
        delivery.delegationID = id
        origins[message] = place
        hold(thread)
        let submission = Task { [weak self] in
            guard let self else { return }
            defer { submissions[message] = nil }
            guard origins[message] === place else { return }
            do {
                try checkOrigin(place)
                if delivery.questions == nil {
                    delivery.questions = (try? await thread.client.openAgentQuestions(in: thread.id)) ?? []
                }
                // Check the destination after reading forms, just before sending the spoken request.
                try await validateOrigin(place, changeReason: "The project changed. The voice request wasn’t sent.")
                submittedMessageIDs.insert(message)
                try await thread.client.send(thread.id, messageID: message, text: delivery.text, delivery: .queue,
                                             offers: thread.outgoingStyle, leavingQuestions: .only(delivery.questions ?? []))
                try checkOrigin(place)
                guard origins[message] === place else { return }
                delivery.state = .admitted
                if failedDelivery == nil || failedDelivery === delivery { dismissRequestIssue() }
                requests.track(message, for: id)
                playFeedback(.admitted)
                announceIfSlow(message, id: id)
                if backgrounded {
                    refreshBackgroundAnswers(in: thread.id)
                } else {
                    await thread.synchronize()
                    refreshForegroundAnswers()
                }
            } catch {
                guard phase == .live, !Task.isCancelled, origins[message] === place else { return }
                delivery.state = .failed
                origins[message] = nil
                reportRequestIssue("The chat didn’t confirm that it received the request.", id: id, delivery: delivery)
                letGo(thread)
            }
        }
        submissions[message] = submission
        return submission
    }

    private func announceIfSlow(_ message: String, id: String) {
        let delay = slowReplyNoticeDelay
        receiptNotices[message] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, phase == .live else { return }
            receiptNotices[message] = nil
            if requests.pending.contains(where: { $0.messageID == message }) {
                comment("I’ve passed that to the chat, and I’m waiting for its answer.", id: id)
            }
        }
    }

    private func reportRequestIssue(_ text: String, id: String, delivery: Delivery? = nil) {
        let oldThread = failedDelivery?.place.thread
        failedDelivery = delivery
        requestRetryPending = false
        requestIssue = text
        if let oldThread { letGo(oldThread) }
        playFeedback(.failed)
        comment(text, id: id)
    }

    func dismissRequestIssue() {
        let oldThread = failedDelivery?.place.thread
        failedDelivery = nil
        requestRetryPending = false
        requestIssue = nil
        if let oldThread { letGo(oldThread) }
    }

    var canRetryRequest: Bool {
        guard case .failed? = failedDelivery?.state else { return false }
        return phase == .live && !requestRetryPending && failedDelivery?.place.isUnchanged == true
    }

    func retryRequest() {
        guard canRetryRequest, let delivery = failedDelivery else { return }
        requestRetryPending = true
        delegation = Task { [weak self, previous = delegation] in
            await previous?.value
            guard let self, failedDelivery === delivery else { return }
            defer { if failedDelivery === delivery { requestRetryPending = false } }
            guard phase == .live, !Task.isCancelled, case .failed = delivery.state else { return }
            await submit(delivery, id: delivery.delegationID)?.value
        }
    }

    func update() async {
        let readers = refreshForegroundAnswers()
        for reader in readers { await reader.value }
    }

    @ObservationIgnored private(set) var foregroundAnswerScans = 0

    @discardableResult
    private func refreshForegroundAnswers() -> [Task<Void, Never>] {
        guard phase == .live, !backgrounded else { return [] }
        invalidate(places.filter { !$0.invalidated && !$0.isUnchanged }, reason: "Live voice ended because the conversation changed.")
        guard phase == .live else { return [] }
        watch()
        var sessions = Set<String>()
        return requests.pending.compactMap { request in
            guard let thread = origins[request.messageID]?.thread, sessions.insert(thread.id).inserted else { return nil }
            foregroundAnswerScans &+= 1
            guard result(for: request.messageID, rows: thread.transcriptRows) != nil else { return nil }
            return scheduleForegroundRead(in: thread)
        }
    }

    private func scheduleForegroundRead(in thread: OCThread) -> Task<Void, Never> {
        needsForegroundRead.insert(thread.id)
        if let existing = foregroundReads[thread.id] { return existing.task }
        let id = UUID()
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            defer {
                if foregroundReads[thread.id]?.id == id {
                    foregroundReads[thread.id] = nil
                    needsForegroundRead.remove(thread.id)
                }
            }
            while phase == .live, !backgrounded, !Task.isCancelled, needsForegroundRead.remove(thread.id) != nil {
                await speakAnswers(in: thread, background: false)
            }
        }
        foregroundReads[thread.id] = (id, task)
        return task
    }

    private func stopForegroundReads() {
        for reader in foregroundReads.values { reader.task.cancel() }
        foregroundReads.removeAll()
        needsForegroundRead.removeAll()
    }

    private func checkOrigin(_ origin: Place) throws {
        try Task.checkCancellation()
        guard phase == .live, !origin.invalidated else { throw CancellationError() }
        guard origin.isUnchanged, origin.thread.client.api.scopeID == workspace.api.scopeID else {
            invalidate([origin], reason: "Live voice ended because the conversation changed.")
            throw CancellationError()
        }
    }

    private func validateOrigin(_ origin: Place, changeReason: String = "Live voice ended because the conversation changed.") async throws {
        try checkOrigin(origin)
        let current: OCSession
        do {
            current = try await origin.thread.client.session(origin.thread.id)
        } catch let error as OCError where error.status == 404 {
            try checkOrigin(origin)
            invalidatePlaces(in: origin.thread.id, reason: "Live voice ended because its conversation was deleted.")
            throw CancellationError()
        }
        try checkOrigin(origin)
        let outdated = places.filter { $0.thread.id == current.id && !$0.invalidated && !$0.matches(current) }
        invalidate(outdated, reason: changeReason)
        try checkOrigin(origin)
    }

    /// The native events still arrive outside the app, but only a pending voice
    /// request needs a history read then. Do not refresh the workspace or chat UI.
    func refreshBackgroundAnswers(in sessionID: String, retry: Bool = true) {
        guard backgrounded, phase == .live,
              let thread = pendingThread(sessionID) else { return }
        // Handle a failed read or message projection lag after the terminal event.
        // Heartbeats only get a single sweep for pending requests, not a separate timer.
        let attempts = retry ? 3 : 1
        needsBackgroundRead[sessionID] = max(needsBackgroundRead[sessionID] ?? 0, attempts)
        guard backgroundReads[sessionID] == nil else { return }
        backgroundReads[sessionID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    backgroundReads[sessionID] = nil
                    needsBackgroundRead[sessionID] = nil
                }
            }
            while backgrounded, phase == .live, !Task.isCancelled,
                  let attempts = needsBackgroundRead.removeValue(forKey: sessionID) {
                for attempt in 0..<attempts {
                    guard canReadBackgroundAnswers(in: thread) else { return }
                    if attempt > 0 {
                        do { try await Task.sleep(for: .milliseconds(attempt == 1 ? 250 : 1_000)) }
                        catch { return }
                        guard canReadBackgroundAnswers(in: thread) else { return }
                    }
                    if let history = try? await readBackgroundHistory(in: thread), canReadBackgroundAnswers(in: thread) {
                        await speakAnswers(in: thread, background: true, rows: history.rows, outOfRange: history.outOfRange)
                    }
                }
            }
        }
    }

    func recoverBackgroundAnswers() {
        for thread in threads { refreshBackgroundAnswers(in: thread.id, retry: false) }
    }

    func recoverForegroundAnswers() { refreshForegroundAnswers() }

    private func pendingThread(_ id: String) -> OCThread? {
        requests.pending.lazy.compactMap { self.origins[$0.messageID]?.thread }.first { $0.id == id }
    }

    private func canReadBackgroundAnswers(in thread: OCThread) -> Bool {
        backgrounded && phase == .live && !Task.isCancelled && pendingThread(thread.id) === thread
    }

    private func readBackgroundHistory(in thread: OCThread) async throws -> (rows: [OCMessage], outOfRange: Set<String>) {
        let pending = Set(requests.pending.map(\.messageID).filter { origins[$0]?.thread === thread })
        // Read the native inbox before history: a prompt promoted between the
        // two reads is still visible in at least one. Don't drop queued work.
        let inbox = try await OCAPI.$readTimeout.withValue(5) { try await thread.client.inbox(thread.id) }
        var rows: [OCMessage] = []
        var cursor: String?
        var seen = Set<String>()
        var newestIDs: [String] = []
        for index in 0..<4 {
            guard canReadBackgroundAnswers(in: thread) else { throw CancellationError() }
            let queryCursor = cursor
            let page = try await OCAPI.$readTimeout.withValue(5) {
                try await thread.client.history(thread.id, cursor: queryCursor)
            }
            guard canReadBackgroundAnswers(in: thread) else { throw CancellationError() }
            if index == 0 { newestIDs = page.rows.map(\.id) }
            rows.insert(contentsOf: page.rows, at: 0)
            cursor = page.next
            if pending.isSubset(of: Set(rows.map(\.id))) { break }
            guard let cursor else { break }
            guard seen.insert(cursor).inserted else { throw OCError("OpenCode repeated a history page.") }
        }
        // Both stock message reads use the same stored row. Paginated history
        // orders those rows by sequence, so recheck the head after proving
        // delivery: a prompt inserted during this sweep can change the head.
        var outOfRange = Set<String>()
        if cursor != nil {
            let missing = pending.subtracting(rows.map(\.id)).subtracting(inbox.compactMap { $0["id"].string })
            for id in requests.pending.lazy.map(\.messageID).filter({ missing.contains($0) }).prefix(4) {
                guard canReadBackgroundAnswers(in: thread) else { throw CancellationError() }
                if let message = try? await readDeliveredMessage(id, in: thread), message.type == "user" {
                    outOfRange.insert(id)
                }
            }
            if !outOfRange.isEmpty {
                guard canReadBackgroundAnswers(in: thread) else { throw CancellationError() }
                let newest = try await OCAPI.$readTimeout.withValue(5) { try await thread.client.history(thread.id) }
                guard canReadBackgroundAnswers(in: thread) else { throw CancellationError() }
                if newest.rows.map(\.id) != newestIDs { outOfRange.removeAll() }
            }
        }
        return (rows, outOfRange)
    }

    private func readDeliveredMessage(_ id: String, in thread: OCThread) async throws -> OCMessage {
        try await OCAPI.$readTimeout.withValue(5) { try await thread.client.message(thread.id, messageID: id) }
    }

    private func stopBackgroundReads() {
        backgroundReads.values.forEach { $0.cancel() }
        backgroundReads.removeAll()
        needsBackgroundRead.removeAll()
    }

    private func result(for id: String, rows: [OCMessage], outOfRange: Set<String> = []) -> String? {
        if outOfRange.contains(id) { return "I couldn’t find that result in the recent conversation. Check it there." }
        return OCLiveRequests.result(id, in: rows, spoken: submittedMessageIDs)
    }

    private func speakAnswers(in thread: OCThread, background: Bool, rows: [OCMessage]? = nil, outOfRange: Set<String> = []) async {
        // One answer at a time per conversation; unrelated conversations can proceed independently.
        while phase == .live, backgrounded == background, !Task.isCancelled,
              let request = requests.pending.first(where: { origins[$0.messageID]?.thread === thread }),
              let origin = origins[request.messageID],
              result(for: request.messageID, rows: rows ?? thread.transcriptRows, outOfRange: outOfRange) != nil {
            do {
                try await OCAPI.$readTimeout.withValue(5) { try await validateOrigin(origin) }
            } catch let error as OCError where (500...599).contains(error.status ?? 0) {
                // A metadata outage doesn't invalidate this call's matching native reply.
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
                // The reply is already available from this call's own conversation.
            } catch {
                return
            }
            guard phase == .live, backgrounded == background, !Task.isCancelled,
                  origins[request.messageID] === origin, origin.isUnchanged,
                  let result = result(for: request.messageID, rows: rows ?? thread.transcriptRows, outOfRange: outOfRange) else { return }
            requests.finish(request.messageID)
            receiptNotices.removeValue(forKey: request.messageID)?.cancel()
            origins[request.messageID] = nil
            if lastDelivery?.message == request.messageID { lastDelivery?.state = .answered }
            playFeedback(.answering(workPending: !requests.pending.isEmpty))
            comment(result, id: request.delegationID)
            letGo(thread)
        }
    }

    /// Follows structural changes in conversations with open requests, not each word of an unfinished reply.
    private func watch() {
        guard !watching, !requests.pending.isEmpty else { return }
        watching = true
        withObservationTracking {
            for thread in threads { _ = thread.transcriptRows }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.watching = false
                self?.refreshForegroundAnswers()
            }
        }
    }

    private func comment(_ text: String, id: String) {
        // The answer is in the conversation too, so a failed announcement loses nothing.
        try? peer?.send(OCLiveRequests.commentary(text, id: id).json())
    }

    private func playFeedback(_ event: OCLiveFeedbackEvent) {
        guard feedbackEnabled else { return }
        peer?.feedback(event)
        if event == .admitted || event == .failed { OCTap.light() }
    }
}

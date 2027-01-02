import AVFAudio
import Foundation
import Observation
import WatchKit

/// A live call that runs on the Watch alone. The server hands out a short-lived pass, sound goes straight to the
/// voice model, and work goes into the chat as ordinary messages.
@MainActor @Observable
final class WatchCall: Identifiable {
    enum Phase: Equatable { case connecting, live, reconnecting, ended }

    /// What the chat said, until a reply has told the owner.
    private struct Answer {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let callID: String
        let request: String
        let payload: WatchTurn.Response
        var text: String { String(payload.text.prefix(4_000)) }
        /// The connection that asked. A new one only knows what it is told.
        let connection: Int
        var arrived = false
    }

    private struct SpokenContext {
        let text: String
        var answers: [WatchTurn.Response] = []
    }

    let id = UUID()
    let chat: OCSession
    private(set) var phase = Phase.connecting
    private(set) var began: Date?
    private(set) var issue: String?
    private(set) var canRetry = false
    /// Requests the chat still works on.
    private(set) var pending = 0
    private(set) var speaking = false
    var muted = false {
        didSet { audio.setFeedbackInputMuted(muted) }
    }

    @ObservationIgnored private weak var model: WatchModel?
    @ObservationIgnored private let client: OCSessionClient?
    @ObservationIgnored private let visibility: WatchHistoryVisibility
    @ObservationIgnored private let audio = WatchCallAudio()
    @ObservationIgnored private var socket: WatchVoiceSocket?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var said: [SpokenContext] = []
    /// The messages this call has put into the chat.
    @ObservationIgnored private var requests: Set<String> = []
    /// A connection can drop at any moment, so these go to the next one too.
    @ObservationIgnored private var answers: [Answer] = []
    @ObservationIgnored private var checkingReplay = false
    /// The answers that the current reply can tell.
    @ObservationIgnored private var telling: Set<String> = []
    /// Counts connections, so an answer never goes to a call the model has forgotten.
    @ObservationIgnored private var connection = 0
    @ObservationIgnored private var replying = false
    @ObservationIgnored private var replyDue = false
    @ObservationIgnored private var item: String?
    /// How much sound the current reply has brought, in milliseconds.
    @ObservationIgnored private var received = 0
    /// The reply that was stopped. Its last sound can still arrive.
    @ObservationIgnored private var cut: String?
    @ObservationIgnored private var greeting = WatchCallGreeting()
    @ObservationIgnored private var playingGreeting = false
    @ObservationIgnored private var callFeedback = false
    @ObservationIgnored private var admittedWork = 0
    @ObservationIgnored private var poller: WatchCallPoller?
    @ObservationIgnored private var waitingForAnswer: [String: CheckedContinuation<WatchTurn.Response, Never>] = [:]
    @ObservationIgnored private var replayTask: Task<Void, Never>?

    init(model: WatchModel, chat: OCSession) {
        self.model = model
        self.chat = chat
        client = model.client
        visibility = model.historyVisibility()
        if let api = model.api { OCVoiceSettingsStore.shared.refresh(api: api) }
    }

    func start() {
        audio.onInterruption = { [weak self] in self?.end("The call was interrupted.") }
        audio.onRouteChange = { [weak self] in self?.stopGreeting() }
        tasks.append(Task { await run() })
    }

    private func run() async {
        guard let api = client?.api, let directory = chat.directory else { return end("This chat can’t take a call.") }
        let voice = WatchVoiceAPI(api: api, directory: directory)
        // Fetch native rows beside setup, then check visibility just before they can be used.
        async let opening = readOpeningHistory()
        var initialModel: String?
        do {
            initialModel = try await OCVoiceCatalogRetry().pick { try await voice.model() }
        } catch {
            guard phase != .ended, !Task.isCancelled else { return }
            let temporary = OCVoiceCatalogRetry.isTemporary(error)
            let problem = temporary && error is OCError ? "OpenCode couldn’t check live voice models." : WatchModel.explain(error)
            return end(problem, canRetry: temporary)
        }
        guard phase != .ended, !Task.isCancelled else { return }
        guard initialModel != nil else { return end(WatchVoiceAPI.noModel, canRetry: true) }
        let store = OCVoiceSettingsStore.shared
        let pendingSettings = store.pendingCallSnapshot(api: api, until: .now + .seconds(1))
        defer { pendingSettings?.cancel() }
        guard await AVAudioApplication.requestRecordPermission() else {
            guard phase != .ended else { return }
            return end("Allow the microphone for Unbound in Settings on your Watch.")
        }
        guard phase != .ended, !Task.isCancelled else { return }
        callFeedback = store.resolvedCallFeedback(api: api) == true
        do {
            try await audio.start(feedbackEnabled: callFeedback)
            guard phase != .ended else { return stopAudioIfCurrent() }
            audio.setFeedbackInputMuted(muted)
        } catch {
            if phase == .ended { return stopAudioIfCurrent() }
            return end(WatchModel.explain(error))
        }
        guard phase != .ended else { return stopAudioIfCurrent() }
        // Keep the same choices for every connection, even if settings change later.
        let settings = await pendingSettings?.value ?? store.snapshot(api: api)
        guard phase != .ended else { return stopAudioIfCurrent() }
        tasks.append(Task { await listen() })
        tasks.append(Task { await keepNetwork() })
        tasks.append(Task { await pollAnswers() })

        let openingHistory = await opening
        var failures = 0
        while phase != .ended {
            do {
                let model = initialModel
                initialModel = nil
                try await converse(voice, model: model, settings: settings, opening: model == nil ? nil : openingHistory) { failures = 0 }
                throw OCError("The call ended.")
            } catch {
                guard phase != .ended else { return }
                failures += 1
                guard began != nil, failures <= 3 else { return end(WatchModel.explain(error)) }
                phase = .reconnecting
                audio.hush()
                try? await audio.activate()
                try? await Task.sleep(for: .seconds(failures))
            }
        }
    }

    private struct OpeningHistory {
        let page: OCHistoryPage
        let at: ContinuousClock.Instant
    }

    private func readOpeningHistory() async -> OpeningHistory? {
        guard let client, let page = try? await client.history(chat.id, limit: 60) else { return nil }
        return .init(page: page, at: .now)
    }

    private func stopAudioIfCurrent() {
        // A suspended start can finish after End. Don't deactivate a newer call's shared audio session.
        if let current = model?.call, current !== self { return }
        audio.stop()
    }

    /// One connection, from its pass to its end.
    private func converse(_ voice: WatchVoiceAPI, model: String?, settings: OCVoiceSettings, opening: OpeningHistory?, onLive: () -> Void) async throws {
        // Never replay the opening transcript across a reconnect; its visibility may have changed.
        if connection > 0 {
            visibility.reconnect()
            poller?.reconnect()
        }
        let current: WatchTranscript?
        if let opening, ContinuousClock.now - opening.at <= .seconds(3), let client {
            current = try? await client.visibleWatchTranscript(opening.page, session: self.model?.chat(chat.id) ?? chat,
                                                              visibility: visibility)
        } else {
            current = await voiceHistory(limit: 60)
        }
        guard phase != .ended, !Task.isCancelled else { return }
        let earlier = said.filter { line in line.answers.allSatisfy { $0.canReplay(in: current, own: requests) } }.map(\.text)
        let instructions = WatchVoiceAPI.instructions(chat: chat.sidebarTitle, recent: current?.recent ?? [],
                                                     earlier: earlier, reconnecting: began != nil)
        let pass = try await voice.open(instructions: instructions, model: model, settings: settings)
        guard phase != .ended else { return }
        let socket = WatchVoiceSocket(url: pass.url, token: pass.token)
        connection += 1
        (self.socket, replying, replyDue, item, telling) = (socket, false, false, nil, [])
        for index in answers.indices { answers[index].arrived = false }
        defer {
            socket.close()
            audio.setFeedbackCallerSpeaking(false)
            greeting.disconnected()
            playingGreeting = false
            if self.socket === socket {
                self.socket = nil
                replayTask?.cancel()
                replayTask = nil
                checkingReplay = false
            }
        }
        let opening = Task {
            try await Task.sleep(for: .seconds(12))
            socket.close()
        }
        defer { opening.cancel() }
        for try await event in socket.events {
            guard phase != .ended else { return }
            if event["type"] == "session.created" {
                opening.cancel()
                phase = .live
                if began == nil { began = .now }
                onLive()
                if let command = greeting.open(event, captureReady: !muted && audio.canGreet, chatTitle: chat.sidebarTitle, settings: settings) {
                    socket.send(command)
                }
                replayTask?.cancel()
                replayTask = nil
                if answers.contains(where: { $0.payload.isChatBacked }) {
                    checkingReplay = true
                    replayTask = Task { @MainActor [self] in await replayAnswers(on: socket) }
                } else if !answers.isEmpty {
                    answers.forEach(send)
                    reply()
                }
            }
            receive(event)
        }
    }

    /// Confirms every chat-backed answer present when the check finishes, including
    /// one that arrived during an earlier read. A failed check keeps every answer
    /// waiting and retries on this connection instead of sending it unverified.
    private func replayAnswers(on socket: WatchVoiceSocket) async {
        var verified = Set<String>()
        var failures = 0
        defer {
            if self.socket === socket {
                checkingReplay = false
                replayTask = nil
            }
        }
        while phase != .ended, !Task.isCancelled, self.socket === socket {
            let pending = answers.filter { $0.payload.isChatBacked && !verified.contains($0.id) }
            if pending.isEmpty {
                if !answers.isEmpty {
                    answers.forEach(send)
                    reply()
                }
                return
            }
            let ids = Set(pending.compactMap(\.payload.requestID))
            let confirmed = await voiceHistory(limit: 60, containing: ids)
            guard phase != .ended, !Task.isCancelled, self.socket === socket else { return }
            guard let confirmed else {
                failures += 1
                let delay = min(8, 1 << min(failures - 1, 3))
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                continue
            }
            failures = 0
            let checked = Set(pending.map(\.id))
            let kept = answers.filter { !checked.contains($0.id) || $0.payload.canReplay(in: confirmed, own: requests) }
            for answer in kept where checked.contains(answer.id) { verified.insert(answer.id) }
            answers = kept
        }
    }

    private func answerPoller() -> WatchCallPoller? {
        guard let client else { return nil }
        if let poller { return poller }
        let created = WatchCallPoller(client: client, visibility: visibility)
        poller = created
        return created
    }

    private func pollAnswers() async {
        while phase != .ended, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, phase != .ended else { return }
            await pollAnswersOnce()
        }
    }

    /// One read a round serves every request this call is still waiting on.
    private func pollAnswersOnce() async {
        guard let poller, !poller.isEmpty else { return }
        let session = model?.chat(chat.id) ?? chat
        let results = await poller.poll(session: session, own: requests)
        for (id, result) in results {
            waitingForAnswer.removeValue(forKey: id)?.resume(returning: result)
        }
    }

    private func voiceHistory(limit: Int, containing ids: Set<String> = []) async -> WatchTranscript? {
        guard let client else { return nil }
        let session = model?.chat(chat.id) ?? chat
        return try? await client.recentWatchTranscript(session, visibility: visibility, limit: limit, containing: ids)
    }

    private func listen() async {
        for await sound in audio.microphone {
            if playingGreeting, !audio.canGreet { stopGreeting() }
            if speaking != audio.isPlaying { speaking = audio.isPlaying }
            guard phase == .live else { continue }
            audio.observeFeedbackOutput()
            guard !muted, !audio.hearsItself else { continue }
            socket?.send(["type": "input_audio_buffer.append", "audio": .string(sound.base64EncodedString())])
        }
    }

    private func keepNetwork() async {
        while phase != .ended {
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, phase != .ended else { return }
            try? await audio.activate()
        }
    }

    private func receive(_ event: OCValue) {
        switch greeting.receive(event) {
        case .unrelated: break
        case .handled: return
        case .send(let command):
            socket?.send(command)
            return
        case .play(let sound):
            guard audio.canGreet, !muted else { return stopGreeting() }
            playingGreeting = true
            audio.play(sound)
            return
        }
        switch event["type"].string {
        case "conversation.item.added", "conversation.item.created":
            if let index = answers.firstIndex(where: { $0.id == event["item"]["id"].string }) { answers[index].arrived = true }
        case "response.created":
            stopGreeting()
            replying = true
            telling = Set(answers.filter(\.arrived).map(\.id))
        case "response.output_audio.delta":
            let incoming = event["item_id"].string
            guard incoming != cut else { return }
            if incoming != item {
                item = incoming
                received = 0
                audio.beginReply()
            }
            if let sound = event["delta"].string.flatMap({ Data(base64Encoded: $0) }) {
                received += sound.count * 1000 / (2 * WatchCallAudio.rate)
                audio.play(sound)
            }
        case "response.output_audio_transcript.done":
            if let line = event["transcript"].string, !line.isEmpty {
                said.append(.init(text: "You: " + line, answers: answers.filter { telling.contains($0.id) }.map(\.payload)))
            }
        case "response.done":
            replying = false
            if event["response"]["status"] != "failed" {
                for answer in answers where telling.contains(answer.id) {
                    said.append(.init(text: "The chat answered “\(answer.request)”: " + answer.text.prefix(600),
                                      answers: [answer.payload]))
                }
                answers.removeAll { telling.contains($0.id) }
            }
            telling = []
            for call in event["response"]["output"].array where call["type"] == "function_call" { ask(call) }
            if replyDue { reply() }
        case "input_audio_buffer.speech_started":
            // Even if the greeting hasn't reached the player yet, the owner goes first.
            audio.setFeedbackCallerSpeaking(true)
            stopGreeting()
            if audio.isPlaying { interrupt() }
        case "input_audio_buffer.speech_stopped":
            audio.setFeedbackCallerSpeaking(false)
        default: break
        }
    }

    /// Stops the reply and tells the model how much of it was heard.
    func interrupt() {
        if playingGreeting { return stopGreeting() }
        guard audio.isPlaying else { return }
        let heard = min(audio.playedMilliseconds, received)
        audio.hush()
        speaking = false
        if replying { socket?.send(["type": "response.cancel"]) }
        if let item {
            cut = item
            socket?.send(["type": "conversation.item.truncate", "item_id": .string(item), "content_index": 0,
                          "audio_end_ms": .number(Decimal(heard))])
        }
    }

    private func stopGreeting() {
        if let command = greeting.cancel() { socket?.send(command) }
        guard playingGreeting else { return }
        playingGreeting = false
        if audio.isPlaying { audio.hush() }
        speaking = false
    }

    private func reply() {
        replyDue = replying
        if !replying { socket?.send(["type": "response.create"]) }
    }

    /// Work goes into the chat, where it stays after the call.
    private func ask(_ call: OCValue) {
        guard call["name"].string == WatchVoiceAPI.tool, let callID = call["call_id"].string else { return }
        let request = call["arguments"].string.flatMap { try? JSONDecoder().decode(OCValue.self, from: Data($0.utf8)) }?["request"].string ?? ""
        let connection = connection
        guard !request.isEmpty else {
            return answer(.init("The request was empty. Ask the owner to repeat it."), to: callID, request, connection)
        }
        said.append(.init(text: "Owner asked: " + request))
        pending += 1
        tasks.append(Task {
            let result = await work(on: request)
            pending -= 1
            guard phase != .ended else { return }
            answer(result, to: callID, request, connection)
        })
    }

    private func answer(_ result: WatchTurn.Response, to callID: String, _ request: String, _ connection: Int) {
        let answer = Answer(callID: callID, request: request, payload: result, connection: connection)
        answers.append(answer)
        // Between two connections it waits for the next one.
        guard phase == .live, socket != nil, !checkingReplay else { return }
        send(answer)
        reply()
    }

    private func send(_ answer: Answer) {
        let item: OCValue = answer.connection == connection
            ? ["id": .string(answer.id), "type": "function_call_output", "call_id": .string(answer.callID), "output": .string(answer.text)]
            : ["id": .string(answer.id), "type": "message", "role": "system",
               "content": [["type": "input_text", "text": .string("The chat’s answer to “\(answer.request)”: \(answer.text)")]]]
        socket?.send(["type": "conversation.item.create", "item": item])
    }

    private func work(on request: String) async -> WatchTurn.Response {
        guard let client else { return .init("Unbound isn’t connected.") }
        let message = OCSessionClient.newMessageID()
        requests.insert(message)
        do {
            try await client.send(chat.id, messageID: message, text: request, delivery: .queue, leavingQuestions: .current)
        } catch {
            if phase == .live { audio.playFeedback(.finished) }
            return .init("The chat didn’t confirm this request. Tell the owner to check the chat before asking again.")
        }
        guard phase != .ended, !Task.isCancelled else { return .init("The call ended first. The answer is in the chat.") }
        admittedWork += 1
        audio.feedbackWorkPending(true)
        audio.playFeedback(.received)
        if callFeedback, AVAudioSession.sharedInstance().allowHapticsAndSystemSoundsDuringRecording {
            WKInterfaceDevice.current().play(.click)
        }
        defer {
            admittedWork -= 1
            audio.feedbackWorkPending(admittedWork > 0)
            audio.resetFeedback()
        }
        guard let poller = answerPoller() else { return .init("Unbound isn’t connected.") }
        poller.add(message)
        return await withCheckedContinuation { continuation in
            waitingForAnswer[message] = continuation
        }
    }

    func end(_ reason: String? = nil, canRetry: Bool = false) {
        guard phase != .ended else { return }
        phase = .ended
        issue = reason
        self.canRetry = canRetry
        tasks.forEach { $0.cancel() }
        tasks = []
        for (_, continuation) in waitingForAnswer {
            continuation.resume(returning: .init("The call ended first. The answer is in the chat."))
        }
        waitingForAnswer.removeAll()
        poller = nil
        replayTask?.cancel()
        replayTask = nil
        checkingReplay = false
        socket?.close()
        socket = nil
        audio.stop()
        if callFeedback, began != nil { WKInterfaceDevice.current().play(.click) }
        if reason == nil { model?.call = nil }
    }
}

import SwiftUI
import WatchKit

@MainActor @Observable
final class WatchChat {
    struct Outgoing: Identifiable, Equatable {
        let id: String
        let text: String
        var problem: String?
        var questions: [String]?
    }

    private var transcript = WatchTranscript(rows: [])
    private var cached: [WatchLine] = []
    private(set) var loaded = false
    private(set) var problem: String?
    /// Messages that the server hasn’t shown yet, oldest first.
    private(set) var outgoing: [Outgoing] = []
    /// The messages whose answers the owner waits for.
    private(set) var waiting: Set<String> = []
    @ObservationIgnored private let history = WatchHistory()
    @ObservationIgnored private weak var model: WatchModel?
    @ObservationIgnored private let client: OCSessionClient
    @ObservationIgnored private let sessionID: String
    @ObservationIgnored private let visibility: WatchHistoryVisibility
    @ObservationIgnored private var relocatedSession: OCSession?

    init(model: WatchModel, client: OCSessionClient, sessionID: String) {
        self.model = model
        self.client = client
        self.sessionID = sessionID
        visibility = model.historyVisibility()
    }

    var lines: [WatchLine] { transcript.lines(over: cached, visibilityConfirmed: !cached.isEmpty) }
    /// Words are on screen that the server hasn't confirmed yet.
    var updating: Bool { !lines.isEmpty && (!loaded || lines != transcript.recent) }

    func read() async {
        var checkedSession: OCSession?
        var checkedMask: WatchHistoryMask?
        var locationChecked = false
        do {
            try await history.read { cursor in
                // Open with a full page. Normal polls need only a small tail.
                let limit = cursor == nil && loaded ? WatchTranscript.pollLimit : WatchTranscript.pageLimit
                return try await client.history(sessionID, cursor: cursor, limit: limit)
            } confirmAnchor: { id in
                do {
                    _ = try await client.message(sessionID, messageID: id)
                    return true
                } catch let error as OCError where error.messageMissing || error.status == 404 {
                    return false
                }
            } refreshVisibility: {
                locationChecked = false
                if problem != nil { visibility.reconnect() }
                let session: OCSession
                if let relocatedSession { session = relocatedSession }
                else if let known = model?.chat(sessionID), known.directory != nil || known.workspaceID != nil { session = known }
                else { session = try await client.session(sessionID) }
                let mask = try await visibility.snapshot(client: client, session: session,
                                                         requiresFresh: relocatedSession != nil && !loaded)
                checkedSession = session
                checkedMask = mask
                return mask
            } confirmLocation: {
                guard let checkedSession else { throw CancellationError() }
                try await visibility.requireCurrentLocation(client: client, session: checkedSession)
                locationChecked = true
            } publish: { updated in
                if locationChecked, let session = checkedSession, let mask = checkedMask, mask.confirmed {
                    cached = history.filling ? (model?.savedLines(in: session, scope: client.api.scopeID) ?? []) : []
                    if !history.filling { model?.save(lines: updated.recent, in: session, scope: client.api.scopeID) }
                } else { cached = [] }
                transcript = updated
                loaded = !history.filling || !updated.lines.isEmpty
                problem = nil
                outgoing.removeAll { message in updated.rows.contains { $0.id == message.id } }
                let open = waiting.filter { WatchTurn.answer(to: $0, in: updated) == nil }
                // One tap, once nothing is left to wait for.
                if open.isEmpty, !waiting.isEmpty { WKInterfaceDevice.current().play(.notification) }
                waiting = open
            }
        } catch let change as WatchHistoryLocationChanged {
            relocatedSession = change.session
            cached = []
            transcript = WatchTranscript(rows: [])
            loaded = false
        } catch is CancellationError {
        } catch {
            cached = []
            problem = WatchModel.explain(error)
        }
    }

    func send(_ text: String) async {
        let message = Outgoing(id: OCSessionClient.newMessageID(), text: text)
        outgoing.append(message)
        await deliver(message)
    }

    /// The same message ID, so a message that did arrive is never sent twice.
    func sendAgain(_ message: Outgoing) async {
        guard let index = outgoing.firstIndex(where: { $0.id == message.id }), outgoing[index].problem != nil else { return }
        outgoing[index].problem = nil
        await deliver(outgoing[index])
    }

    private func deliver(_ message: Outgoing) async {
        waiting.insert(message.id)
        do {
            let questions: [String]
            if let saved = message.questions { questions = saved }
            else {
                questions = try await client.openAgentQuestions(in: sessionID)
                guard let index = outgoing.firstIndex(where: { $0.id == message.id }) else { return }
                outgoing[index].questions = questions
            }
            try await client.send(sessionID, messageID: message.id, text: message.text, leavingQuestions: .only(questions))
            await read()
        } catch {
            waiting.remove(message.id)
            guard let index = outgoing.firstIndex(where: { $0.id == message.id }) else { return }
            outgoing[index].problem = WatchModel.explain(error)
        }
    }
}

struct WatchChatView: View {
    let model: WatchModel
    let sessionID: String

    var body: some View {
        if let client = model.client {
            WatchConversation(model: model, sessionID: sessionID, client: client)
                .id("\(client.api.scopeID):\(sessionID):\(model.chat(sessionID)?.directory ?? ""):\(model.chat(sessionID)?.workspaceID ?? "")")
        }
    }
}

private struct WatchConversation: View {
    let model: WatchModel
    let sessionID: String
    @State private var chat: WatchChat

    init(model: WatchModel, sessionID: String, client: OCSessionClient) {
        self.model = model
        self.sessionID = sessionID
        _chat = State(initialValue: WatchChat(model: model, client: client, sessionID: sessionID))
    }

    private var asks: [WatchAsk] { model.asks(in: sessionID) }
    private var working: Bool { !chat.waiting.isEmpty || model.busy.contains(sessionID) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if !chat.loaded, chat.lines.isEmpty, chat.problem == nil {
                    ProgressView().frame(maxWidth: .infinity).accessibilityLabel("Loading")
                }
                ForEach(chat.lines) { line in
                    if line.mine {
                        VStack(alignment: .trailing, spacing: 2) {
                            mine(line.text)
                            if line.edited == true {
                                Text("Edited").font(.caption2).foregroundStyle(WatchStyle.muted)
                            }
                        }
                    } else { said(line.text) }
                }
                // Under the newest words, where the screen rests.
                if let problem = chat.problem { Text(verbatim: problem).font(.footnote).foregroundStyle(WatchStyle.muted) }
                else if chat.updating { Text("Updating…").font(.footnote).foregroundStyle(WatchStyle.muted) }
                ForEach(chat.outgoing) { message in
                    mine(message.text).opacity(0.7)
                    if let problem = message.problem {
                        Text(verbatim: problem).font(.footnote).foregroundStyle(WatchStyle.refuseInk)
                        Button("Try again") { Task { await chat.sendAgain(message) } }.buttonStyle(WatchButtonStyle())
                    }
                }
                ForEach(asks) { ask in
                    NavigationLink(value: WatchPlace.ask(ask.id)) { Text(verbatim: ask.title).lineLimit(4) }
                        .buttonStyle(WatchButtonStyle(kind: .main))
                }
                if working, asks.isEmpty { thinking }
                controls
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle(model.chat(sessionID)?.sidebarTitle ?? "Chat")
        // Beside the messages, never before them.
        .task { await model.refresh(home: false) }
        // A live call covers this screen and shares its visibility check, so pause polling until it closes.
        .task(id: model.call == nil) {
            guard model.call == nil else { return }
            while !Task.isCancelled {
                // Inventory and native history each have their own cadence.
                if working { Task { await model.refresh(home: false) } }
                await chat.read()
                try? await Task.sleep(for: .seconds(working ? 2 : 6))
            }
        }
    }

    private var thinking: some View {
        VStack(spacing: 4) {
            WatchMark(size: 56, moving: true)
            Text("Thinking…").font(.headline)
            if !chat.waiting.isEmpty {
                Text("Lower your wrist. A tap tells you when it’s done.")
                    .font(.footnote).foregroundStyle(WatchStyle.muted).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var controls: some View {
        HStack {
            TextFieldLink(prompt: Text("Message")) { Label("Message", systemImage: "keyboard") } onSubmit: { text in
                Task { await chat.send(text) }
            }
            .buttonStyle(WatchRoundStyle())
            Spacer()
            Button("Talk live", systemImage: "waveform") {
                model.talk(in: model.chat(sessionID))
            }
            .buttonStyle(WatchRoundStyle(kind: .main, size: 52))
        }
        .padding(.top, 4)
    }

    private func mine(_ text: String) -> some View {
        Text(verbatim: text).font(.callout).foregroundStyle(WatchStyle.mineInk)
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(WatchStyle.mine, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 24)
    }

    private func said(_ text: String) -> some View {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text))
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

import SwiftUI

/// Who wrote a message that OpenCode stores the same way as the owner's own.
enum OCMessageSender: Equatable, Sendable {
    /// The conversation that started this task and directs it.
    case coordinator
    /// Another conversation passed the message on.
    case conversation(String, name: String? = nil)

    /// The app puts this on everything the owner sends, so those messages never need checking.
    static let owner = OCSessionClient.ownerKey

    static func origin(_ row: OCValue) -> (id: String?, name: String?)? { OCMessage.agentOrigin(row) }

    /// `directions` are the words the parent conversation is known to have sent to this task.
    /// A message that nothing accounts for stays the owner's. Its wording is never a reason to think otherwise.
    static func of(_ row: OCValue, text: String?, parentID: String?, directions: Set<String>) -> Self? {
        guard row["type"] == "user", !OCMessage.sentByOwner(row) else { return nil }
        if let from = origin(row) {
            return from.id != nil && from.id == parentID ? .coordinator : .conversation(from.id ?? "", name: from.name)
        }
        guard parentID != nil, let text else { return nil }
        return OCTaskBrief.text(text, inTask: true) != nil || directions.contains(trimmed(text)) ? .coordinator : nil
    }

    /// Whether the message itself says that another agent wrote it.
    static func isMarked(_ row: OCValue) -> Bool {
        !OCMessage.sentByOwner(row) && (origin(row) != nil || OCTaskBrief.text(row["text"].string, inTask: true) != nil)
    }

    /// Whether only the parent conversation can tell who wrote this.
    static func needsParent(_ row: OCValue, text: String?) -> Bool {
        guard row["type"] == "user", origin(row) == nil,
              !OCMessage.sentByOwner(row), let text, !text.isEmpty else { return false }
        return OCTaskBrief.text(text, inTask: true) == nil
    }

    fileprivate static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The parent's own record of each time it wrote to the task.
    static func directions(to child: String, in rows: [OCMessage]) -> Set<String> {
        Set(rows.filter { $0.type == "assistant" }.flatMap(\.parts).compactMap { part in
            guard part.type == "tool", part.raw["name"].string == "subagent" else { return nil }
            let state = part.raw["state"]
            guard state["input"]["sessionID"].string == child || state["metadata"]["sessionID"].string == child else { return nil }
            return state["input"]["prompt"].string.map(trimmed)
        })
    }

    @MainActor func title(in sessions: [OCSession], parentID: String?) -> String {
        let id = switch self {
        case .coordinator: parentID
        case .conversation(let id, _): id
        }
        let session = sessions.first { $0.id == id }
        switch self {
        case .coordinator:
            // A task can start tasks of its own. Then the one above it is not a channel's coordinator.
            guard let session else { return String(localized: "From another agent") }
            return session.parentID == nil ? String(localized: "From the coordinator")
                : String(localized: "From \(session.displayName)")
        case .conversation(_, let name):
            guard let label = session?.sidebarTitle ?? name else { return String(localized: "From another conversation") }
            return String(localized: "From \(label)")
        }
    }
}

/// Finds which messages in a task its parent conversation sent, by reading the parent's own record of them.
@MainActor
enum OCTaskDirections {
    /// Reopening a task shows its messages the right way at once.
    private(set) static var known: [String: Set<String>] = [:]

    struct Request: Equatable {
        let task: String
        let parent: String
        /// Messages that nothing accounts for yet, with the time of the earliest.
        let texts: [String]
        let since: Date?
        /// Nil while one of them still waits its turn.
        let latest: Date?
    }

    static func find(_ request: Request, client: OCSessionClient, update: (Set<String>) -> Void) async {
        // The message can arrive just before the parent's own record of it.
        for delay in [0, 2, 6] {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let found = await load(request, client: client), !Task.isCancelled else { return }
            update(found)
            guard !Set(request.texts.map(OCMessageSender.trimmed)).isSubset(of: found),
                  abs(request.latest?.timeIntervalSinceNow ?? 0) < 60 else { return }
        }
    }

    private static func load(_ request: Request, client: OCSessionClient) async -> Set<String>? {
        var found = known[request.task] ?? []
        let wanted = Set(request.texts.map(OCMessageSender.trimmed))
        var cursor: String?
        var seen = Set<String>()
        // A long conversation above an old task is not worth reading to its start.
        for _ in 0..<6 {
            guard !wanted.isSubset(of: found) else { break }
            guard let page = try? await client.history(request.parent, cursor: cursor, limit: 100), !Task.isCancelled else {
                return nil
            }
            found.formUnion(OCMessageSender.directions(to: request.task, in: page.rows))
            // The parent's turn begins before the message it sends, sometimes by a long way.
            if let since = request.since, let oldest = page.rows.first?.createdAt,
               oldest < since.addingTimeInterval(-3_600) { break }
            guard let next = page.next, seen.insert(next).inserted else { break }
            cursor = next
        }
        known[request.task] = found
        return found
    }
}

/// A message from another agent takes one line until it is opened, so it never reads as the owner's own.
struct OCAgentMessageRow: View {
    struct Entry: Identifiable {
        let id: String
        let sender: String
        let text: String
        var taskLinks: [OCTranscriptReplyLink] = []
        var updates: [OCMessageUpdate] = []
        var reaction: String? = nil
        var target: OCReactionTarget?
        var date: Date?
        var ownerReaction: String?
        var highlighted = false
        var pictures: [OCMediaItem] = []
        var task: OCInternalMessages.TaskLink? = nil
        var delivery: OCArtifactItem.Delivery?
    }

    let title: String
    let text: String
    let key: String
    let open: Bool
    var entries: [Entry] = []
    var quiet = false
    var openTask: ((OCSession) -> Void)? = nil
    var pictureAPI: OCAPI? = nil
    var openPictures: ((Int, [OCMediaItem]) -> Void)? = nil
    var taskRow: ((OCInternalMessages.TaskLink) -> OCMessageTaskRow)? = nil
    var taskReading: OCTranscriptTaskReading? = nil
    var inTranscript = false
    var target: OCReactionTarget?
    var date: Date?
    var ownerReaction: String?
    let actions: OCAgentMessageActions
    let toggle: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.colorSchemeContrast) private var contrast
    /// In a transcript group, inherited expansion does not count as a tap.
    @State private var requestedOpen: Bool?

    private var rowInk: Color { quiet && contrast != .increased ? palette.faint : palette.muted }

    private var line: String {
        text.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#*"))) }
            .first { !$0.isEmpty } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: quiet ? 4 : 6) {
            Button {
                if inTranscript { requestedOpen = !open }
                toggle()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: quiet ? 5 : 9) {
                    if !quiet { Image(systemName: "arrow.turn.down.right").font(.footnote).accessibilityHidden(true) }
                    if type.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) { words(lines: quiet ? nil : 2) }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: quiet ? 5 : 7) { words(lines: 1) }
                    }
                    Spacer(minLength: 0)
                }
                .multilineTextAlignment(.leading)
                .foregroundStyle(rowInk)
                .padding(.leading, quiet ? 14 : 5)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(entries.isEmpty
                ? (open ? "Hides the message" : "Shows the whole message")
                : (open ? "Hides the messages" : "Shows the whole messages"))
            .accessibilityIdentifier("message.agent." + key)
            .contextMenu {
                if !open, !text.isEmpty || entries.contains(where: { !$0.text.isEmpty }) {
                    Button("Copy text", systemImage: "doc.on.doc") {
                        copyOCTranscriptText(entries.isEmpty ? text : entries.lazy.filter { !$0.text.isEmpty }.map(\.text).joined(separator: "\n\n"))
                    }
                }
            }
            .background {
                if let taskReading { Color.clear.modifier(taskReading) }
            }
            if open {
                if entries.isEmpty {
                    message(.init(id: key, sender: title, text: text, target: target, date: date, ownerReaction: ownerReaction))
                } else {
                    ForEach(entries) { entry in
                        Group {
                            if let task = entry.task, let taskRow {
                                taskRow(task)
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: entry.sender).font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                                    if !entry.text.isEmpty {
                                        message(entry)
                                            .environment(\.ocArtifactDelivery, entry.delivery)
                                    }
                                    if let pictureAPI, let openPictures, !entry.pictures.isEmpty {
                                        OCPictureGroup(api: pictureAPI, items: entry.pictures, wideSingle: false, open: openPictures)
                                    }
                                    ForEach(entry.updates.indices, id: \.self) { index in
                                        Label(entry.updates[index].now, systemImage: "arrow.turn.down.right")
                                            .font(.footnote).foregroundStyle(palette.muted)
                                    }
                                    if entry.text.isEmpty, let reaction = entry.reaction {
                                        OCReactionPills(agent: reaction, owner: nil, remove: nil)
                                    }
                                }
                            }
                        }
                        .id(entry.id)
                    }
                }
            }
        }
        .ocKeepsInView(open: open, permitsChange: {
            guard inTranscript else { return true }
            let tapped = requestedOpen == open
            requestedOpen = nil
            return tapped
        })
    }

    private func message(_ entry: Entry) -> some View {
        OCAgentMessageText(entry: entry, actions: actions, openTask: openTask)
    }

    @ViewBuilder private func words(lines: Int?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: quiet ? 5 : 7) {
            Text(verbatim: title).font(quiet ? .footnote : .subheadline.weight(.medium))
                .foregroundStyle(quiet ? rowInk : palette.ink)
                .lineLimit(lines).layoutPriority(1)
            if quiet {
                Image(systemName: "chevron.right").font(.caption2)
                    .rotationEffect(.degrees(open ? 90 : 0)).accessibilityHidden(true)
            } else {
                OCDisclosureChevron(open: open)
            }
        }
        if !open, !line.isEmpty { Text(verbatim: line).font(.footnote).lineLimit(lines ?? 2).truncationMode(.tail) }
    }
}

extension OCAgentMessageRow.Entry {
    /// The quote an answer to this entry carries. Another agent's message names its sender.
    func replyQuote(date: Date?) -> OCReplyTo? {
        guard let target else { return nil }
        return OCReplyTo(messageID: target.messageID, partID: target.partID, mine: false, sender: sender, text: text, date: date)
    }
}

/// The chat that owns the opened message, not the chat the message came from.
struct OCAgentMessageActions {
    let thread: OCThread
    let canReply: Bool
    let canReact: Bool
    let selecting: Binding<String?>
    let reading: () -> Void
    let inspect: (OCMessagePanel) -> Void
}

private struct OCAgentMessageText: View {
    let entry: OCAgentMessageRow.Entry
    let actions: OCAgentMessageActions
    let openTask: ((OCSession) -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocOpenedParts) private var openedParts
    @State private var choosingEmoji = false
    @State private var finding = false
    @State private var press = OCPress()

    private var selecting: Bool { actions.selecting.wrappedValue == entry.id }
    private var canReply: Bool { actions.canReply && entry.target != nil && !selecting }
    private var canReact: Bool { actions.canReact && entry.target != nil && !selecting }

    var body: some View {
        VStack(alignment: .leading, spacing: -9) {
            bubble(selecting: selecting)
                #if os(iOS)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { if !selecting { press.measure($0, in: entry.id) } }
                .gesture(OCTouchPlace { if !selecting { press.began(entry.id, at: $0, height: $1) } })
                .background(alignment: .topLeading) {
                    if selecting, finding {
                        bubble(selecting: false, finding: true)
                            .frame(width: press.widths[entry.id], alignment: .topLeading)
                            .ocPressedPlace(at: press.point, text: entry.text, verbatim: false,
                                            scrolled: press.sideways(in: entry.id).blocks) { press.place = $0 }
                            .environment(\.ocOutOfSight, true)
                            .environment(\.ocReadingRow, nil)
                            .hidden().allowsHitTesting(false).accessibilityHidden(true)
                            .task {
                                try? await Task.sleep(for: .milliseconds(600))
                                if !Task.isCancelled { finding = false }
                            }
                    }
                }
                #endif
                .ocMessageMenu(text: entry.text, press: press, key: entry.id, ink: palette.ink, fill: palette.subtle,
                               active: !selecting) {
                    menu
                }
                .popover(isPresented: $choosingEmoji) {
                    OCReactionGrid(current: entry.ownerReaction) { emoji in
                        choosingEmoji = false
                        react(emoji)
                    }
                    .presentationCompactAdaptation(.popover)
                }
            if entry.reaction != nil || entry.ownerReaction != nil {
                OCReactionPills(agent: entry.reaction, owner: entry.ownerReaction,
                                remove: canReact ? { if let emoji = entry.ownerReaction { react(emoji) } } : nil)
            }
        }
        #if os(macOS)
        // Keep the hover buttons in their own gutter beside the text, as ordinary messages do.
        .padding(.trailing, entry.target == nil ? 0 : 76)
        .modifier(OCMessageHover(enabled: canReply, canReact: canReact, mine: false, reply: { reply() }) { menu })
        #endif
        .onChange(of: choosingEmoji) { _, choosing in openedParts?.choosing = choosing }
        .onDisappear {
            if choosingEmoji { openedParts?.choosing = false }
            doneSelecting()
        }
    }

    private func bubble(selecting: Bool, finding: Bool = false) -> some View {
        Group {
            if selecting {
                OCMessageSelection(text: entry.text, verbatim: false, ink: palette.ink, press: press, done: doneSelecting)
            } else {
                OCMessageText(text: entry.text, verbatim: false, key: entry.id, taskLinks: entry.taskLinks,
                              openTask: openTask, finding: finding, sideways: finding ? nil : press.sideways(in: entry.id))
                    .tint(palette.info)
                    #if os(macOS)
                    .textSelection(.enabled)
                    #endif
            }
        }
        .foregroundStyle(palette.ink)
        .lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            if entry.highlighted, !selecting, !finding {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(palette.accent, lineWidth: 2).padding(-3)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var menu: some View {
        let respond: (() -> Void)? = canReply ? { self.reply() } : nil
        OCMessageMenuActions(text: entry.text, key: entry.id, reply: respond,
                             select: { selectWords() }, inspect: actions.inspect)
        if canReact {
            OCReactionMenuRow(current: entry.ownerReaction, question: OCReactions.asks(entry.text), react: { react($0) }) {
                actions.reading()
                choosingEmoji = true
            }
        }
    }

    private func selectWords() {
        actions.reading()
        #if os(iOS)
        finding = press.key == entry.id && !UIAccessibility.isVoiceOverRunning
        #endif
        if !finding { press.place = nil }
        actions.selecting.wrappedValue = entry.id
    }

    private func reply() {
        guard let target = entry.target else { return }
        let date = entry.date ?? actions.thread.timelineRows.first { $0.id == target.messageID }?.createdAt
        guard let quote = entry.replyQuote(date: date) else { return }
        actions.thread.reply(to: quote)
    }

    private func react(_ emoji: String) {
        guard let target = entry.target else { return }
        let text = entry.text
        Task { await actions.thread.react(emoji, to: target, text: text) }
    }

    private func doneSelecting() {
        if selecting { actions.selecting.wrappedValue = nil }
    }
}

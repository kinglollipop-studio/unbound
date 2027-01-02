import SwiftUI

/// Keep inspectors attached to the transcript while scrolling recycles bubbles.
enum OCMessagePanel: Identifiable {
    case receipt(OCToolCard), attachment(OCMessageAttachment), details(OCMessage), pasted(OCOpenedPaste)
    case update(OCMessage, OCConversationUpdate)
    case file(directory: String, path: String)
    case drive(directory: String, open: OCDriveOpen)
    case media(OCMediaItem)
    #if os(iOS)
    case shareText(String, String)
    #endif
    var id: String {
        switch self {
        case let .receipt(row): "receipt-" + row.id
        case let .attachment(file): "attachment-" + file.id
        case let .details(message): "details-" + message.id
        case let .pasted(paste): "pasted-" + paste.text.id.uuidString
        case let .update(message, _): "update-" + message.id
        case let .file(_, path): "file-" + path
        case let .drive(_, open): "drive-" + open.id
        case let .media(item): "media-" + item.id
        #if os(iOS)
        case let .shareText(key, _): "share-" + key
        #endif
        }
    }
    @MainActor @ViewBuilder func content(api:OCAPI) -> some View {
        switch self {
        case let .attachment(file): OCMediaPreview(api:api,item:.attachment(file))
        case let .pasted(paste): OCPastedTextView(paste: paste.text, insert: paste.insert, remove: paste.remove)
        case let .file(directory, path): OCLinkedFile(api: api, directory: directory, path: path)
        case let .drive(directory, open): OCDrivePanel(drive: OCGoogleDrive(api: api, directory: directory), open: open)
        case let .media(item): OCMediaPreview(api: api, item: item)
        #if os(iOS)
        case let .shareText(_, text): OCTranscriptShare(text: text)
        #endif
        default: if let facts { OCActivityDetail(facts: facts) }
        }
    }

    /// The same facts fill a page or open below the row that names them.
    @MainActor var facts: OCActivityFacts? {
        switch self {
        case let .receipt(row):
            let state = row.activityFailed ? "Couldn’t finish this step" : row.inProgress ? "In progress" : "Completed"
            return OCActivityFacts(title: row.activityTitle,
                             icon: row.activityFailed ? "exclamationmark.circle" : row.inProgress ? "clock" : "checkmark.circle",
                             summary: row.problem ?? state, fields: [], technical: [
                                ("Tool", row.name), ("State", row.status), ("Input", row.input.rendered),
                                ("Output", row.output.compactMap { $0["text"].string }.joined(separator:"\n")),
                                ("Error", row.error.rendered), ("Tool ID", row.id)
                             ])
        case let .update(message, update):
            return OCActivityFacts(title: update.title, icon: update.icon, summary: update.detail,
                             fields: update.fields + [("When", message.createdAt?.formatted() ?? "")],
                             technical: update.technical + [("Message ID", message.id)])
        case let .details(message):
            let error = message.raw["error"]
            let description = message.raw["description"].string
            let text = message.ownText ?? message.parts.compactMap { message.words(in: $0) }.joined(separator: "\n")
            let failed = message.outcome == "failed" || error != .null
            let title = failed ? "Couldn’t finish the request" : message.activityLabel
            let summary = OCActivityProblem.reason(error, provider: OCActivityProblem.provider(of: message)) ?? (failed ? "The request stopped before it could finish." : "")
            // A message's own words are already in the conversation behind this page.
            let isMessage = ["user", "assistant"].contains(message.type)
            let model = OCModelReference(native: message.raw["model"])
            return OCActivityFacts(title: title, icon: failed ? "exclamationmark.circle" : "info.circle", summary: summary,
                             fields: [("Message", description == nil && message.type != "skill" && !isMessage ? text : ""),
                                      ("Summary", message.raw["summary"].string ?? ""),
                                      ("When", message.createdAt?.formatted(date: .abbreviated, time: .shortened) ?? ""),
                                      ("Model", model?.modelID ?? ""),
                                      ("Provider", model.map { OCProviderName.title($0.providerID) } ?? ""),
                                      ("Effort", model?.variant.map(OCEffort.title) ?? "")],
                             // An ordinary message has nothing to diagnose.
                             technical: isMessage && !failed ? [] : [
                                ("Agent ID", message.raw["agent"].string ?? ""),
                                ("Status", message.outcome ?? message.finish ?? message.raw["status"].string ?? ""),
                                ("Error", error.rendered), ("Retry", message.raw["retry"]["error"].rendered),
                                ("Command", message.raw["command"].string ?? ""), ("Output", message.raw["output"].rendered),
                                ("Update", description ?? ""),
                                ("Instructions", description != nil || message.type == "skill" ? text : ""),
                                ("Message ID", message.id)
                             ], page: isMessage ? "Message details" : "Activity")
        default: return nil
        }
    }
}

struct OCMessageView: View {
    let inspect: (OCMessagePanel) -> Void
    var message: OCMessage
    @Binding var expanded: Set<String>
    @Binding var selecting: String?
    /// What is open and selected now. A binding can't tell an earlier value from the current one.
    let expandedKeys: Set<String>
    let selectedKey: String?
    let reading: () -> Void
    let taskIndex: OCTranscriptChildIndex
    let workspace: OCWorkspace
    /// The conversation this message is in. A task can be open beside it.
    let thread: OCThread
    let reads: OCTranscriptDecisionReads
    let activeChildren: Set<String>
    let connected: Bool
    let archived: Bool
    let isVisible: Bool
    var offersDelete = false
    /// The other agent that wrote this, and what to call it.
    var sender: String?
    /// A confirmed inbox item doesn't have a history row a new quote can jump to yet.
    var allowsReply = true
    /// One that hasn't left this device has its own Edit.
    var allowsEdit = true
    /// A newer message replaces this one.
    var edited = false
    /// OpenCode is writing this reply now.
    let writing: Bool
    var reactions = OCReactions.OnMessage()
    /// What the agent said later about this message.
    var updates: [OCMessageUpdate] = []
    @Environment(\.ocUpdateMovement) private var movement
    var fallback: OCFallbackChange?
    let followUps: [OCReplyFollowUp]
    let onFollowUp: (OCReplyFollowUp) -> Void
    /// Asks again for a picture or video. Nil once the conversation has moved on.
    var askAgain: ((String) -> Void)?
    /// Opens this chat's model list. Set on a failed reply that nothing came after.
    var changeModel: (() -> Void)?
    let openChild: (OCSession) -> Void
    /// Shows the message that an answer quotes.
    var openQuote: (OCReplyTo) -> Void = { _ in }
    var handoffNotes: [OCInternalMessages.Note] = []
    var receivesLiveWords = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocReplyPlace) private var place
    @Environment(\.ocTranscriptRests) private var transcriptRests
    @Environment(\.ocCompactChatEditing) private var compactTail
    /// The reply whose full list of emoji is open.
    @State private var choosingEmoji: String?
    @State private var press = OCPress()
    /// The text whose pressed words are being looked up, just after Select text.
    @State private var finding: String?

    private var hasBubble: Bool { Self.hasBubble(message, sender: sender) }

    nonisolated static func hasBubble(_ message: OCMessage, sender: String?) -> Bool {
        guard sender == nil, let text = message.text, !text.isEmpty, OCTaskBrief.suggestion(text) == nil else { return false }
        let sent = OCSentText.read(message.raw, text: text)
        return !sent.words.isEmpty || sent.reply != nil
    }

    nonisolated static func hasActionText(_ text: String) -> Bool {
        text.contains { !$0.isWhitespace }
    }

    /// The plain text a long-press preview shows for this bubble.
    nonisolated static func menuPreviewText(_ text: String, updated: OCUpdatedText?, quote: OCReplyTo? = nil) -> String {
        let shown: String
        if let updated {
            if updated.folds { shown = updated.now?.now ?? text }
            else if let now = updated.now { shown = now.now + "\n\n" + updated.text }
            else { shown = updated.text }
        } else {
            shown = text
        }
        if shown.isEmpty, let quote { return quote.name + ": " + quote.quote }
        return shown
    }

    var body: some View {
        // Only the currently writable row observes its words. The equality
        // check and historical rows still use the structural message.
        var shown = self
        if receivesLiveWords, !transcriptRests { shown.message = thread.displayingLiveWords(in: message) }
        return shown.rendered
    }

    private var rendered: some View {
        Group {
            switch message.type {
            case "user":
                VStack(alignment:.trailing, spacing:8) {
                    let suggestion = OCTaskBrief.suggestion(message.text)
                    if let title = suggestion == nil ? sender : String(localized: "From a suggestion"),
                       let text = suggestion ?? OCTaskBrief.text(message.text, inTask: true) ?? message.text, !text.isEmpty {
                        OCAgentMessageRow(title: title, text: text, key: message.id,
                                          open: expanded.contains(message.id), quiet: suggestion == nil,
                                          target: allowsReply ? .init(messageID: message.id, partID: message.id) : nil,
                                          date: message.createdAt, ownerReaction: reactions.owner[message.id],
                                          actions: agentMessageActions) {
                            reading()
                            if expanded.contains(message.id) { expanded.remove(message.id) } else { expanded.insert(message.id) }
                        }
                    } else if let text = message.text, !text.isEmpty {
                        let sent = OCSentText.read(message.raw, text: text)
                        let visitor = OCVisitorFeedbackBatch.read(message.raw, text: text)
                        if let visitor {
                            OCVisitorQuoteCard(batch: visitor)
                                .padding(15)
                                .background(palette.subtle, in: .rect(cornerRadius: 22))
                                .frame(maxWidth: 544)
                                .padding(.leading, bubbleInset(mine: true))
                                .accessibilityIdentifier("message.visitor-feedback." + message.id)
                                .contextMenu {
                                    Button("Copy text", systemImage: "doc.on.doc") {
                                        copyOCTranscriptText(visitor.readableText)
                                    }
                                    if let deleteAction { deleteAction }
                                }
                            if let emoji = reactions.agent {
                                OCReactionPills(agent: emoji, owner: nil, remove: nil).padding(.top, -12)
                            }
                        } else if !sent.pastes.isEmpty {
                            OCSentPastes(pastes: sent.pastes.map { OCPastedText($0) },
                                         open: { inspect(.pasted(.init(text: $0))) },
                                         swipeReply: { paste in swipeReply(paste.text, key: message.id, mine: true) }) { paste in
                                actions(paste.text, key: message.id, mine: true)
                                if message.deleteMenuSurface == .paste { deleteAction }
                            }
                        }
                        if visitor == nil, !sent.words.isEmpty || sent.reply != nil {
                            bubble(sent.shown, key:message.id, mine:true, quote: sent.reply, comments: sent.comments)
                        }
                    }
                    OCInlineAttachments(api: workspace.api, files: message.files,
                                        deleteMessage: message.deleteMenuSurface == .attachment ? deleteAction : nil,
                                        openPictures: openPictures) { file in
                        inspect(.attachment(file))
                    }
                    // Words carry their own reaction. A message with only files or pastes has no bubble for it.
                    if let emoji = reactions.agent, !hasBubble {
                        OCReactionPills(agent: emoji, owner: nil, remove: nil).padding(.top, -14)
                    }
                    if edited {
                        Text("Edited").font(.caption).foregroundStyle(palette.muted)
                            .padding(.trailing, 8).padding(.top, -3)
                            .accessibilityIdentifier("message.edited." + message.id)
                    }
                }
                .frame(maxWidth:.infinity,alignment:.trailing)
            case "synthetic" where taskIndex.failure(message.id) != nil:
                if let failure = taskIndex.failure(message.id) {
                    OCFailedTaskLine(failure: failure, messageID: message.id, details: { inspect(.details(message)) }) {
                        openChild(failure.task)
                    }
                }
            case "synthetic":
                if let notice = OCInternalMessages.driveUploadNotice(message) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Google Drive upload needs attention", systemImage: "exclamationmark.circle")
                            .font(.callout.weight(.semibold))
                        Text(verbatim: notice).font(.subheadline)
                    }
                    .foregroundStyle(palette.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                } else if let made = OCMadeMedia(message), let place {
                    OCMadeMediaView(made: made, messageID: message.id, place: place, workspace: workspace, askAgain: askAgain) {
                        inspect(.media($0))
                    }
                }
            case "assistant":
                VStack(alignment:.leading,spacing:10) {
                    ForEach(message.parts) { part in
                        let presentation = taskIndex.assistantPart(part, in: message)
                        if presentation.words != nil || !presentation.tasks.isEmpty {
                            VStack(alignment: .leading, spacing: 0) {
                                if !presentation.tasks.isEmpty {
                                    OCMessageTasks(tasks: presentation.tasks, partID: part.id, workspace: workspace, reads: reads,
                                                   active: activeChildren, connected: connected, isVisible: isVisible,
                                                   receipt: presentation.receipt,
                                                   inspect: inspect, open: openChild)
                                        .padding(.bottom, presentation.words == nil ? 0 : -7)
                                }
                                if let display = presentation.words {
                                    let finished = thread.hasFinished(part, of: message)
                                    bubble(display, key: part.id, mine: false,
                                           writing: writing && !finished && part.id == message.parts.last?.id, finished: finished)
                                }
                            }
                        }
                        if let note = handoffNotes.first(where: { $0.id == part.id }), let anchor = note.handoff,
                           handoffNotes.last(where: { $0.handoff == anchor })?.id == part.id {
                            handoffDisclosure(anchor)
                        }
                        if let tool = part.tool, !OCMadeMedia.onlyLooked(tool, at: place?.made ?? []) {
                            let files = tool.conversationFiles
                            let pictures = files.map(OCMediaItem.attachment).filter(\.isPicture)
                            if !pictures.isEmpty {
                                OCPictureGroup(api: workspace.api, items: pictures, open: openPictures)
                                    .messageDeleteMenu(message.deleteMenuSurface == .activity ? deleteAction : nil)
                            }
                            ForEach(files.filter { !OCMediaItem.attachment($0).isPicture }) { file in
                                OCMediaButton(api: workspace.api, item: .attachment(file)) { inspect(.attachment(file)) }
                                    .messageDeleteMenu(message.deleteMenuSurface == .activity ? deleteAction : nil)
                            }
                        }
                    }
                    if message.retryAttempt != nil && message.raw["error"] == .null {
                        Button { inspect(.details(message)) } label: {
                            Label("Trying again…", systemImage: "arrow.clockwise")
                                .font(.footnote).foregroundStyle(palette.muted)
                        }
                        .buttonStyle(.plain)
                    }
                    if message.raw["error"] != .null {
                        let provider = OCActivityProblem.provider(of: message)
                        Button { inspect(.details(message)) } label: {
                            Label(OCActivityProblem.reason(message.raw["error"], provider: provider) ?? "The reply couldn’t be completed.", systemImage: "exclamationmark.circle")
                                .font(.callout).foregroundStyle(palette.warn)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("conversation.failure")
                        if let changeModel, OCActivityProblem.providerReason(message.raw["error"], provider: provider) != nil {
                            Button(action: changeModel) {
                                Text("Change model").font(.callout.weight(.medium)).foregroundStyle(palette.accentInk)
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("conversation.failure.model")
                        }
                    }
                    if !followUps.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { replies }.fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 3) { replies }
                        }
                    }
                }
            case "idle":
                if let outcome = message.outcome, outcome != "succeeded" {
                    Button { inspect(.details(message)) } label: {
                        Label(outcome == "interrupted" ? "Stopped before finishing" : OCActivityProblem.closing(message, in: thread.timelineRows) ?? "The work stopped before it was finished.",
                              systemImage: outcome == "interrupted" ? "stop.circle" : "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(outcome == "interrupted" ? palette.muted : palette.warn)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("conversation.failure")
                }
            case "model-switched":
                if let fallback { switched(fallback) }
            default:
                EmptyView()
            }
        }
    }

    private func handoffDisclosure(_ anchor: String) -> some View {
        let key = "handoff-" + anchor
        let entries = handoffNotes.filter { $0.handoff == anchor }.map {
            OCAgentMessageRow.Entry(id: $0.id, sender: String(localized: "Coordinator"), text: $0.text,
                                    taskLinks: taskIndex.replyLinks(for: $0.id),
                                    target: .init(messageID: $0.sourceMessage, partID: $0.id),
                                    ownerReaction: reactions.owner[$0.id],
                                    delivery: .init(session: thread.id, message: $0.sourceMessage))
        }
        return OCAgentMessageRow(title: String(localized: "Handoff to another agent"), text: "", key: key,
                                 open: expanded.contains(key), entries: entries, quiet: true, openTask: openChild,
                                 actions: agentMessageActions) {
            reading()
            if expanded.contains(key) { expanded.remove(key) } else { expanded.insert(key) }
        }
    }

    private var agentMessageActions: OCAgentMessageActions {
        .init(thread: thread, canReply: isVisible && allowsReply && !archived, canReact: isVisible && !archived,
              selecting: $selecting, reading: reading, inspect: inspect)
    }

    /// A picture opens beside the chat with the others it came with. Any other file opens on its own page.
    private func openPictures(_ index: Int, _ pictures: [OCMediaItem]) {
        guard let place else {
            if case .attachment(let file) = pictures[index] { inspect(.attachment(file)) }
            return
        }
        place.open(.pictures(pictures, start: index))
    }

    private func switched(_ change: OCFallbackChange) -> some View {
        let key = "switch-" + message.id
        let open = expanded.contains(key)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                reading()
                if open { expanded.remove(key) } else { expanded.insert(key) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: "arrow.left.arrow.right").font(.footnote).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 7) {
                            Text(verbatim: change.title).font(.subheadline.weight(.medium)).foregroundStyle(palette.ink)
                            OCDisclosureChevron(open: open)
                        }
                        if !open, let detail = change.detail { Text(verbatim: detail).font(.footnote) }
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(palette.muted)
                .padding(.leading, 5)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityHint(open ? "Hides the details" : "Shows the details")
            .accessibilityIdentifier("conversation.fallback")
            if open, let update = OCConversationUpdate(message, sessions: []),
               let facts = OCMessagePanel.update(message, update.explained(by: change)).facts {
                OCActivityFactsView(facts: facts)
            }
        }
        .ocKeepsInView(open: open)
    }

    private var replies: some View {
        ForEach(Array(followUps.enumerated()), id: \.offset) { index, action in
            followUpButton(action, index: index)
        }
    }

    private func followUpButton(_ action: OCReplyFollowUp, index: Int) -> some View {
        Button { onFollowUp(action) } label: {
            HStack(spacing: 7) {
                Image(systemName: action.kind == .task ? "checklist" : "arrow.turn.down.right")
                    .font(.caption.weight(.semibold)).accessibilityHidden(true)
                Text(verbatim: action.label).multilineTextAlignment(.leading)
            }
            .font(.subheadline.weight(.medium))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .frame(minHeight: 36)
            .background(palette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.8))
            .shadow(color: .black.opacity(0.08), radius: 2, y: 1)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .disabled(!isVisible || !connected)
        .accessibilityHint(action.kind == .task ? "Review a new task" : "Send this message")
        .accessibilityIdentifier("conversation.follow-up.\(action.kind.rawValue).\(index)")
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    /// What a bubble leaves free on its far side. A reply uses the whole width, as cards do.
    private func bubbleInset(mine: Bool) -> CGFloat {
        #if os(iOS)
        if !mine { return 0 }
        if horizontalSizeClass == .compact { return 17 }
        return 48
        #else
        // The buttons that appear beside a message: one for the owner's, two for a reply.
        return mine ? 48 : 76
        #endif
    }

    @discardableResult private func reply(_ text: String, key: String, mine: Bool) -> Bool {
        guard selecting != key else { return false }
        let target = OCReplyTo(messageID: message.id, partID: key, mine: mine, text: text, date: message.createdAt)
        return thread.reply(to: target)
    }

    private var canEdit: Bool {
        allowsEdit && !archived && message.isEditable(sender: sender, inTask: thread.session.parentID != nil)
    }

    private func swipeReply(_ text: String, key: String, mine: Bool) -> (() -> Bool)? {
        guard allowsReply, isVisible, !archived, selecting != key, Self.hasActionText(text) else { return nil }
        return { reply(text, key: key, mine: mine) }
    }

    private func bubble(_ text:String, key:String, mine:Bool, quote: OCReplyTo? = nil,
                        comments: OCSentComments? = nil, writing: Bool = false, finished: Bool = false) -> some View {
        let choosing = selecting == key
        let canReact = !mine && !choosing && finished && isVisible && !archived
        let canReply = allowsReply && isVisible && !choosing && !archived && Self.hasActionText(text)
        let updated = mine || updates.isEmpty || writing ? nil : updatedText(text, key: key)
        let agent = mine ? reactions.agent : nil, owner = reactions.owner[key]
        return VStack(alignment: mine ? .trailing : .leading, spacing: -9) {
            words(text, key: key, mine: mine, quote: quote, comments: comments, writing: writing,
                  completing: finished && thread.connected, choosing: choosing)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { if !choosing { press.measure($0, in: key) } }
                #if os(iOS)
                .gesture(OCTouchPlace { if !choosing { press.began(key, at: $0, height: $1) } })
                #endif
                .background(alignment: .topLeading) {
                    if choosing, finding == key { finder(text, key: key, mine: mine, quote: quote) }
                }
                .ocMessageMenu(text: Self.menuPreviewText(text, updated: updated, quote: quote), press: press, key: key,
                               ink: mine ? palette.userBubbleInk : palette.ink,
                               fill: mine ? palette.userBubble : palette.assistantBubble, active: !choosing) {
                    // While words are being selected, a long press belongs to the text.
                    menu(text, key: key, mine: mine, canReact: canReact)
                }
                .ocReactionPopover(
                    isPresented: Binding(get: { choosingEmoji == key }, set: { if !$0, choosingEmoji == key { choosingEmoji = nil } }),
                    current: owner, press: press, key: key, canReact: canReact
                ) {
                    react($0, text, key: key)
                }
                #if os(iOS)
                .modifier(OCReplySwipeBubble(reply: swipeReply(text, key: key, mine: mine)))
                #endif
            if agent != nil || owner != nil {
                OCReactionPills(agent: agent, owner: owner, remove: canReact ? { if let owner { react(owner, text, key: key) } } : nil)
            }
        }
        .padding(mine ? .leading : .trailing, bubbleInset(mine: mine))
        #if os(macOS)
        .modifier(OCMessageHover(enabled: canReply, canReact: canReact, mine: mine,
                                 reply: { reply(text, key: key, mine: mine) }) {
            menu(text, key: key, mine: mine, canReact: canReact)
        })
        #endif
        .frame(maxWidth:.infinity,alignment:mine ? .trailing : .leading)
    }

    private func react(_ emoji: String, _ text: String, key: String) {
        Task { await thread.react(emoji, to: .init(messageID: message.id, partID: key), text: text) }
    }

    /// The message as it was when it was pressed. The text for selecting has other line breaks in its tables and code.
    private func finder(_ text: String, key: String, mine: Bool, quote: OCReplyTo?) -> some View {
        words(text, key: key, mine: mine, quote: quote, writing: false, choosing: false, finding: true)
            .frame(width: press.widths[key], alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .ocPressedPlace(at: press.point, text: mine || updates.isEmpty ? text : updatedText(text, key: key)?.text ?? text, verbatim: mine,
                            scrolled: press.sideways(in: key).blocks) { press.place = $0 }
            .environment(\.ocOutOfSight, true)
            .environment(\.ocReadingRow, nil)
            .hidden().allowsHitTesting(false).accessibilityHidden(true)
            .task {
                try? await Task.sleep(for: .milliseconds(600))
                if finding == key { finding = nil }
            }
    }

    private func words(_ text: String, key: String, mine: Bool, quote: OCReplyTo?, comments: OCSentComments? = nil,
                       writing: Bool, completing: Bool = false, choosing: Bool, finding: Bool = false) -> some View {
        let updated = mine || updates.isEmpty || writing ? nil : updatedText(text, key: key)
        let moves = finding || choosing ? nil : movement
        let before = updated == nil ? nil : moves.flatMap { updatedText(text, key: key, updates: $0.before) }
        let crossing = moves.flatMap { moves in updated.flatMap { OCCrossing(moves.id, from: before, to: $0) } }
        let old = "earlier-" + key
        let folded = updated?.folds == true && !choosing && !expanded.contains(old)
        return VStack(alignment: .leading, spacing: 0) {
            if let now = updated?.now {
                OCUpdateLine(update: now, movement: before?.now == now ? nil : moves, opens: moves?.opens == true && before?.now == nil)
            }
            VStack(alignment:.leading,spacing:9) {
                if updated?.folds == true {
                    OCEarlierButton(open: !folded) {
                        reading()
                        if folded { expanded.insert(old) } else { expanded.remove(old) }
                    }
                    .accessibilityIdentifier("message.earlier." + key)
                }
                if let quote {
                    if quote.isPlan {
                        OCReplyQuote(reply: quote, ink: palette.userBubbleInk, bar: palette.accent)
                            .accessibilityIdentifier("message.quote." + key)
                    } else {
                        Button { openQuote(quote) } label: {
                            OCReplyQuote(reply: quote, ink: palette.userBubbleInk, bar: palette.accent)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows the original message")
                        .accessibilityIdentifier("message.quote." + key)
                    }
                }
                if choosing {
                    OCMessageSelection(text: updated?.text ?? text, verbatim: mine, ink: mine ? palette.userBubbleInk : palette.ink, press: press) {
                        if selecting == key { selecting = nil }
                    }
                } else if let comments {
                    OCSentCommentsView(sent: comments, ink: palette.userBubbleInk)
                        .accessibilityIdentifier("message.comments." + key)
                } else if !text.isEmpty, !folded {
                    OCMessageText(text: updated?.text ?? text, verbatim: mine, key: key,
                                  taskLinks: mine ? [] : taskIndex.replyLinks(for: key), writing: writing,
                                  ink: mine ? palette.userBubbleInk : palette.ink, openTask: openChild, finding: finding,
                                  sideways: finding ? nil : press.sideways(in: key), completesLiveText: completing,
                                  lastComposerKeystroke: { thread.lastComposerKeystroke })
                        .environment(\.ocCrossing, crossing)
                        .tint(mine ? palette.userBubbleInk : palette.info)
                        .fixedSize(horizontal:false,vertical:true)
                        .accessibilityIdentifier("message.bubble." + key)
                        .modifier(OCEditAction(edit: mine && !finding && canEdit ? { thread.edit(message) } : nil))
                        .modifier(OCEarlierText(earlier: updated?.folds == true))
                    #if os(macOS)
                        // Selectable plain text answers a right-click with the system text menu,
                        // which hides this message's own. Select text is in that menu.
                        .modifier(OCSelectable(enabled: !mine))
                    #endif
                }
            }
        }
        .ocKeepsInView(open: !finding && updated?.folds == true && expanded.contains(old))
        .lineSpacing(3)
        .padding(.horizontal,16).padding(.top,13)
        .padding(.bottom, compactTail && !mine ? 2 : 13)
        .foregroundStyle(mine ? palette.userBubbleInk : palette.ink)
        .background(mine ? palette.userBubble : palette.assistantBubble,
                    in:RoundedRectangle(cornerRadius:22,style:.continuous))
        .duetOwnerShadow(palette,isOwner:mine)
        #if os(macOS)
        .background {
            if mine, let lasso = thread.macLasso, lasso.prompt == key {
                OCMacLassoFrame { owner, frame in
                    lasso.rememberSource(owner, frame: frame)
                } forget: { owner in
                    lasso.forgetSource(owner)
                }
            }
        }
        #endif
    }

    /// An update goes to the text that has its words, or to the message's last one.
    private func updatedText(_ text: String, key: String) -> OCUpdatedText? { updatedText(text, key: key, updates: updates) }

    private func updatedText(_ text: String, key: String, updates: [OCMessageUpdate]) -> OCUpdatedText? {
        let texts = thread.nativeParts(of: message).filter { $0.transcriptText?.isEmpty == false }
        let last = texts.last?.id == key
        let here = updates.filter { update in
            let named = !update.all && !update.words.isEmpty
            let owner = named ? texts.last { $0.transcriptText?.localizedCaseInsensitiveContains(update.words) == true }?.id : nil
            return owner.map { $0 == key } ?? last
        }
        return here.isEmpty ? nil : OCUpdatedText(text, updates: here, last: last)
    }

    /// Keep the existing actions in place; the destructive action always comes last.
    @ViewBuilder private func menu(_ text: String, key: String, mine: Bool, canReact: Bool) -> some View {
        actions(text, key: key, mine: mine, select: {
            reading()
            finding = pressed(key) ? key : nil
            if finding == nil { press.place = nil }
            selecting = key
        })
        if canReact {
            OCReactionMenuRow(current: reactions.owner[key], question: OCReactions.asks(text),
                              react: { react($0, text, key: key) }, more: {
                                  reading()
                                  choosingEmoji = key
                              })
        }
        if let deleteAction { deleteAction }
    }

    private var deleteAction: OCDeleteMessageButton? {
        guard isVisible, offersDelete else { return nil }
        return OCDeleteMessageButton(workspace: workspace, thread: thread, messageID: message.id, deletesTurn: message.type == "user")
    }

    /// A menu opened with VoiceOver has no place in the text, so all of it is selected.
    private func pressed(_ key: String) -> Bool {
        #if os(iOS)
        press.key == key && !UIAccessibility.isVoiceOverRunning
        #else
        false
        #endif
    }

    /// Without `select`, the text is a long paste in a block.
    private func actions(_ text: String, key: String, mine: Bool, select: (() -> Void)? = nil) -> some View {
        OCMessageMenuActions(text: text, key: key,
                             reply: allowsReply && !archived ? { _ = reply(text, key: key, mine: mine) } : nil,
                             edit: mine && canEdit ? { thread.edit(message) } : nil,
                             select: select, inspect: inspect)
    }
}

struct OCMessageMenuActions: View {
    let text: String
    let key: String
    let reply: (() -> Void)?
    var edit: (() -> Void)? = nil
    let select: (() -> Void)?
    let inspect: (OCMessagePanel) -> Void

    var body: some View {
        if OCMessageView.hasActionText(text) {
            if let reply {
                Button("Reply", systemImage: "arrowshape.turn.up.left", action: reply)
                    .accessibilityIdentifier("message.reply")
            }
            if let edit {
                Button("Edit", systemImage: "pencil", action: edit)
                    .accessibilityIdentifier("message.edit")
            }
            // iOS and macOS add Ask Siri to a menu that has an item called exactly "Copy".
            Button("Copy text", systemImage: "doc.on.doc") {
                copyOCTranscriptText(text)
            }
            .accessibilityIdentifier("message.copy")
            if let select {
                Button("Select text", systemImage: "text.cursor", action: select)
                    .accessibilityIdentifier("message.select-text")
            }
            #if os(iOS)
            Button("Share", systemImage: "square.and.arrow.up") { inspect(.shareText(key, text)) }
                .accessibilityIdentifier("message.share")
            #else
            // Mac menus show no pictures beside the other items.
            ShareLink(item: text) { Text("Share…") }.accessibilityIdentifier("message.share")
            #endif
        }
    }
}

extension View {
    /// Keep the system menu and its actions, without asking iOS to scale a whole transcript bubble into the preview.
    @MainActor @ViewBuilder func ocMessageMenu<Items: View>(text: String, press: OCPress, key: String, ink: Color, fill: Color,
                                                           active: Bool = true,
                                                           @ViewBuilder items: () -> Items) -> some View {
        #if os(iOS)
        // Without a menu, a long press belongs to text selection; an empty menu would still show the preview.
        if active {
            contextMenu(menuItems: items) {
                OCMessageMenuPreview(text: text, press: press, key: key, ink: ink, fill: fill)
            }
        } else {
            self
        }
        #else
        if active { contextMenu(menuItems: items) } else { self }
        #endif
    }
}

#if os(iOS)
private struct OCMessageMenuPreview: View {
    let text: String
    let press: OCPress
    let key: String
    let ink: Color
    let fill: Color
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        // Build only the excerpt on press, never another copy of the message's Markdown layout.
        Text(verbatim: excerpt)
            .font(.body)
            .foregroundStyle(ink)
            .lineLimit(type.isAccessibilitySize ? 2 : 4)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16).padding(.vertical, 13)
            .frame(maxWidth: 320, alignment: .leading)
            .background(fill)
            .accessibilityIdentifier("message.menu.preview")
    }

    private var excerpt: String {
        let limit = 220
        let position = UIAccessibility.isVoiceOverRunning ? nil : press.previewPosition(in: key)
        let start: Int
        if let position, !text.dropFirst(limit).isEmpty {
            // Approximate the place by reading order; a table or code block needn't be laid out again.
            let count = text.count
            start = min(count - 60, max(0, Int(CGFloat(count) * position) - 48))
        } else {
            start = 0
        }
        var tail = text.dropFirst(start)
        if start > 0, let word = tail.prefix(24).firstIndex(where: \.isWhitespace) { tail = tail[word...] }
        let shown = tail.prefix(limit).trimmingCharacters(in: .whitespacesAndNewlines)
        return (start > 0 ? "…" : "") + shown + (tail.dropFirst(limit).isEmpty ? "" : "…")
    }
}
#endif

/// The new state on top of an earlier message.
private struct OCUpdateLine: View {
    let update: OCMessageUpdate
    let movement: OCUpdateMovement?
    let opens: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let movement {
            OCUpdateClock { time in
                let share = opens ? OCUpdateMovement.opening(time) : 1
                OCOpeningLayout(share: share) {
                    line(check: OCUpdateMovement.check(time)).offset(y: -6 * (1 - share))
                }
                .opacity(share)
                .clipped()
            }
            .id(movement.id)
        } else {
            line(check: 1)
        }
    }

    private func line(check: Double) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        return layout {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.channelTint("teal"))
                    .scaleEffect(check).accessibilityHidden(true)
                Text(OCTranscriptBlock.styled(update.now)).fontWeight(.semibold).foregroundStyle(palette.ink)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let date = update.date {
                Text(Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
                     : date.formatted(.dateTime.month(.abbreviated).day()))
                    .font(.subheadline).foregroundStyle(palette.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, 9)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Updated: \(String(OCTranscriptBlock.styled(update.now).characters))"))
        .accessibilityIdentifier("message.updated")
    }
}

private struct OCEarlierButton: View {
    let open: Bool
    let toggle: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                Text("Earlier message")
                OCDisclosureChevron(open: open)
            }
            .font(.subheadline.weight(.semibold)).foregroundStyle(palette.muted)
            .frame(minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open ? Text("Open") : Text("Closed"))
        // The row is tall enough to tap, but doesn't push the text around it apart. The largest text fills it.
        .padding(.vertical, typeSize.isAccessibilitySize ? 0 : -9)
    }
}

/// The menu's Edit, for VoiceOver.
private struct OCEditAction: ViewModifier {
    let edit: (() -> Void)?
    @ViewBuilder func body(content: Content) -> some View {
        if let edit { content.accessibilityAction(named: "Edit", edit) } else { content }
    }
}

/// An outdated message that was opened again steps back behind a line.
private struct OCEarlierText: ViewModifier {
    let earlier: Bool
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content.opacity(earlier ? 0.72 : 1)
            .padding(.leading, earlier ? 14 : 0)
            .overlay(alignment: .leading) {
                if earlier { Capsule().fill(palette.border).frame(width: 2).accessibilityHidden(true) }
            }
    }
}

extension OCMessageView {
    /// The disclosure and selection keys that belong to this bubble alone, derived from the rows it shows.
    private var ownKeys: Set<String> {
        var bases = [message.id]
        bases += message.parts.map(\.id)
        for note in handoffNotes {
            bases.append(note.id)
            bases.append(note.sourceMessage)
            if let handoff = note.handoff { bases.append(handoff) }
        }
        var keys = Set(bases)
        for base in bases {
            keys.insert("earlier-" + base)
            keys.insert("handoff-" + base)
        }
        keys.insert("switch-" + message.id)
        return keys
    }
}

/// Most changes in a conversation touch one message. The others keep what they already drew.
extension OCMessageView: @MainActor Equatable {
    static func == (one: Self, other: Self) -> Bool {
        guard one.message == other.message else { return false }
        let keysChanged = one.expandedKeys != other.expandedKeys || one.selectedKey != other.selectedKey
        let keys = keysChanged ? one.ownKeys : []
        let expansionMatches = one.expandedKeys == other.expandedKeys
            || keys.allSatisfy { one.expandedKeys.contains($0) == other.expandedKeys.contains($0) }
        let oneSelected = one.selectedKey.flatMap { keys.contains($0) ? $0 : nil }
        let otherSelected = other.selectedKey.flatMap { keys.contains($0) ? $0 : nil }
        let selectionMatches = one.selectedKey == other.selectedKey || oneSelected == otherSelected
        return expansionMatches && selectionMatches
            && one.connected == other.connected && one.archived == other.archived && one.isVisible == other.isVisible && one.sender == other.sender
            && one.allowsReply == other.allowsReply && one.allowsEdit == other.allowsEdit && one.edited == other.edited
            && one.offersDelete == other.offersDelete
            && one.receivesLiveWords == other.receivesLiveWords
            && one.writing == other.writing && one.reactions == other.reactions && one.updates == other.updates && one.fallback == other.fallback
            && one.followUps == other.followUps && one.handoffNotes == other.handoffNotes
            && (one.askAgain == nil) == (other.askAgain == nil) && (one.changeModel == nil) == (other.changeModel == nil)
            && one.workspace === other.workspace && one.thread === other.thread && one.taskIndex.matches(other.taskIndex, for: one.message)
            && (one.activeChildren == other.activeChildren || !one.taskIndex.showsTasks(for: one.message))
    }
}

#if os(macOS)
private struct OCSelectable: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) } else { content }
    }
}
#endif

extension OCMessage {
    var activityLabel: String {
        switch type {
        case "user": return OCMessageSender.isMarked(raw) ? "Message from another agent" : "Your message"
        case "assistant": return "Reply"
        case "idle": return outcome == "interrupted" ? "Work stopped" : "Work finished"
        case "system": return "Conversation instructions"
        case "synthetic": return raw["metadata"]["source"] == "subagent" ? "Task update" : "Background update"
        case "skill": return "Using " + (raw["name"].string ?? "a skill")
        case "compaction":
            switch raw["status"].string {
            case "running": return "Summarizing earlier messages…"
            case "failed": return "Couldn’t summarize earlier messages"
            default: return "Summarized earlier messages"
            }
        case "shell":
            if let code = raw["exit"].int { return code == 0 ? "Ran a command" : "A command didn’t finish successfully" }
            return "Command details"
        default: return raw["description"].string ?? "Conversation update"
        }
    }
}

extension OCValue {
    var rendered: String {
        if self == .null { return "" }
        return string ?? (try? json(pretty:true)) ?? ""
    }
}

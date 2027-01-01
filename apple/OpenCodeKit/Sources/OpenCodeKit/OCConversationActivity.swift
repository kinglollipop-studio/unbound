import SwiftUI

/// Show the same conversation while a turn streams, after reconnecting and in
/// task chat. Keep all native rows on the thread for receipts and pagination.
enum OCConversationRows {
    static func visible(_ rows: [OCMessage], links: OCTranscriptChildIndex, captionsBefore: Set<String> = [],
                        fallbacks: Set<String> = [], gaps: Set<String> = []) -> [OCMessage] {
        var replyFailed = false
        return rows.filter { row in
            if gaps.contains(row.id) { replyFailed = false }
            let caption = captionsBefore.contains(row.id)
            switch row.type {
            case "user":
                replyFailed = false
                return caption || row.hasConversationContent
            case "assistant":
                replyFailed = row.raw["error"] != .null
                return caption || row.hasConversationContent || links.showsTasks(for: row) || hasInspection(row)
            case "synthetic":
                return caption || links.failure(row.id) != nil || OCMadeMedia(row) != nil
                    || OCInternalMessages.driveUploadNotice(row) != nil
            case "idle":
                defer { replyFailed = false }
                return caption || (!replyFailed && row.hasConversationContent)
            default:
                return caption || fallbacks.contains(row.id)
            }
        }
    }

    /// Loaded disclosures can still be opened while searching older pages for
    /// an owner-facing reply. They don't stand in for that reply's history anchor.
    static func hasInspection(_ row: OCMessage) -> Bool {
        !row.inspections.isEmpty
    }
}

extension OCMessage {
    enum DeleteMenuSurface: Equatable { case bubble, attachment, paste, activity }

    var deleteMenuSurface: DeleteMenuSurface? {
        switch type {
        case "user":
            if let text {
                let sent = OCSentText.read(raw, text: text)
                if !sent.words.isEmpty || sent.reply != nil { return .bubble }
                if !sent.pastes.isEmpty { return .paste }
            }
            return files.isEmpty ? nil : .attachment
        case "assistant":
            return parts.contains { words(in: $0) != nil } ? .bubble : .activity
        default:
            return nil
        }
    }

    /// A backfill budget counts settled replies, not working text before a
    /// tool that the transcript may fold based on the rest of the turn.
    var isReadableBackfillMessage: Bool {
        guard type == "assistant" else { return isReadableHistoryAnchor }
        if retryAttempt != nil || raw["error"] != .null || hasConversationToolFiles { return true }
        guard finish != nil else { return false }
        let parts = parts
        let start = parts.lastIndex { $0.type == "tool" }.map { $0 + 1 } ?? 0
        return parts[start...].contains { words(in: $0) != nil }
    }

    /// Plain handoffs can be read on demand, but don't stand in for the conversation when it opens.
    var isReadableHistoryAnchor: Bool {
        (hasConversationContent && !OCInternalMessages.isPlainHandoff(self)) || OCMadeMedia(self) != nil
            || OCInternalMessages.driveUploadNotice(self) != nil
    }
}

/// Only build these groups on request. No extra transcript or server-side log.
struct OCConversationActivity: View {
    let workspace: OCWorkspace
    let thread: OCThread
    @State private var expanded = Set<String>()
    @Environment(\.duetPalette) private var palette

    private struct Entry: Identifiable {
        let message: OCMessage
        var steps: [OCMessagePart] = []
        var recovered = Set<String>()
        var id: String { steps.first?.id ?? message.id }
    }
    private struct Day: Identifiable {
        let id: String
        let date: Date?
        var entries: [Entry]
    }

    enum HistoryNotice: Equatable {
        case loading, failed(String), empty
    }

    nonisolated static func historyNotice(loaded: Bool, error: String?, workspaceError: String? = nil,
                                          empty: Bool, hasEarlier: Bool) -> HistoryNotice? {
        if let reason = error ?? workspaceError { return .failed(reason) }
        if !loaded { return .loading }
        return empty && !hasEarlier ? .empty : nil
    }

    private func days(_ entries: [Entry]) -> [Day] {
        entries.reduce(into: []) { days, entry in
            let date = entry.message.createdAt.map { Calendar.autoupdatingCurrent.startOfDay(for: $0) }
            if let last = days.last, last.date == date { days[days.count - 1].entries.append(entry) }
            else { days.append(Day(id: entry.id, date: date, entries: [entry])) }
        }
    }

    private var entries: [Entry] {
        let rows = thread.timelineRows
        let index = OCTranscriptActivity(rows, links: .init(messages: [], children: [], parentID: thread.id))
        var result: [Entry] = []
        for row in index.messages {
            switch row.type {
            case "user": continue
            case "assistant":
                for part in row.parts {
                    if let steps = index.groups[part.id] {
                        result.append(Entry(message: row, steps: steps, recovered: index.recovered))
                    }
                }
                if row.retryAttempt != nil || row.raw["error"] != .null { result.append(Entry(message: row)) }
            case "idle" where row.outcome == "succeeded": continue
            // An emoji is on its message in the chat.
            case "synthetic" where row.isReaction: continue
            // Shortening a chat is housekeeping. Only a failure needs a line.
            case "compaction" where row.raw["status"].string != "failed": continue
            default: result.append(Entry(message: row))
            }
        }
        return result.reversed()
    }

    var body: some View {
        let items = entries
        let tasks = thread.childSessions + workspace.sessions
        let eligible = workspace.canDeleteMessages(in: thread) ? thread.deletableMessageIDs : []
        let stepActions = thread.timelineRows.reduce(into: [String: OCDeleteMessageButton]()) { actions, message in
            guard eligible.contains(message.id), message.deleteMenuSurface == .activity else { return }
            for part in message.parts { actions[part.id] = deleteAction(message.id) }
        }
        OCOpeningScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                OCMessageDeletionNotice(thread: thread)
                Text("Tools and updates for \(thread.session.displayName), newest first.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                ForEach(days(items)) { day in
                    VStack(alignment: .leading, spacing: 4) {
                        if let date = day.date {
                            Text(date, format: .dateTime.weekday(.wide).month().day())
                                .font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(day.entries) { item in
                            if item.id != day.entries.first?.id { Divider() }
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Group {
                                    if !item.steps.isEmpty {
                                        OCActivityDisclosure(steps: item.steps, recovered: item.recovered,
                                                             expanded: $expanded, animated: thread.connected, tasks: tasks,
                                                             api: workspace.api, deleteAction: { stepActions[$0] })
                                    } else {
                                        event(item.message)
                                            .messageDeleteMenu(item.message.deleteMenuSurface == .activity && eligible.contains(item.message.id)
                                                ? deleteAction(item.message.id) : nil)
                                    }
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                if let time = item.message.createdAt {
                                    Text(time, format: .dateTime.hour().minute())
                                        .font(.caption).monospacedDigit().foregroundStyle(palette.muted)
                                }
                            }
                        }
                    }
                }
                switch Self.historyNotice(loaded: thread.loaded, error: thread.connected ? nil : thread.error,
                                          workspaceError: thread.connected ? nil : workspace.error, empty: items.isEmpty,
                                          hasEarlier: thread.older != nil || thread.paging) {
                case .loading:
                    ProgressView("Loading activity…")
                case .failed(let reason):
                    ContentUnavailableView("Couldn’t load activity", systemImage: "exclamationmark.circle",
                                           description: Text(verbatim: reason))
                case .empty:
                    ContentUnavailableView("Nothing here yet", systemImage: "clock.arrow.circlepath",
                                           description: Text("The tools Unbound uses, and updates from tasks, appear here."))
                case nil: EmptyView()
                }
                if thread.older != nil {
                    if let reason = thread.olderError {
                        Text(verbatim: reason).font(.footnote).foregroundStyle(palette.warn)
                    }
                    Button(thread.paging ? "Loading…" : "Show earlier activity") {
                        Task { await thread.loadOlder() }
                    }.disabled(thread.paging)
                }
            }
            .padding(20).frame(maxWidth: 680, alignment: .leading).frame(maxWidth: .infinity)
        }
        .task(id: workspace.isOnline && thread.connected ? thread.messageDeletions.generation : nil) {
            if workspace.isOnline, thread.connected { await thread.refreshMessageDeletions() }
        }
        .background(palette.background)
        .navigationTitle("Conversation activity")
    }

    private func deleteAction(_ messageID: String) -> OCDeleteMessageButton {
        OCDeleteMessageButton(workspace: workspace, thread: thread, messageID: messageID, deletesTurn: false)
    }

    /// A task's notice names the task when it is still in the list.
    private func label(_ message: OCMessage) -> String {
        Self.label(message, tasks: thread.childSessions + workspace.sessions)
    }

    nonisolated static func label(_ message: OCMessage, tasks: [OCSession] = []) -> String {
        switch message.type {
        case "idle" where message.outcome == "failed" || message.raw["error"] != .null:
            return "Couldn’t finish the request"
        case "assistant":
            if message.raw["error"] != .null { return "Couldn’t finish the request" }
            if message.retryAttempt != nil { return "Trying again…" }
        case "synthetic":
            let notice = message.raw["metadata"]
            if notice["source"].string == "subagent", let id = notice["childID"].string,
               let task = tasks.first(where: { $0.id == id }) {
                return task.displayName + (notice["state"].string == "completed" ? " finished" : " sent an update")
            }
        default: break
        }
        return message.activityLabel
    }

    private func event(_ message: OCMessage) -> some View {
        let agents = thread.session.workspaceID == nil ? workspace.catalogs.claudeProjectModels[thread.directory]?.catalog.agents : nil
        let update = OCConversationUpdate(message, sessions: workspace.sessions, agents: agents ?? [])
        let open = expanded.contains(message.id)
        return VStack(alignment: .leading, spacing: 2) {
            Button {
                if open { expanded.remove(message.id) } else { expanded.insert(message.id) }
            } label: {
                // The same row as the tool steps above and below it.
                HStack(spacing: 7) {
                    Text(verbatim: update?.title ?? label(message)).multilineTextAlignment(.leading)
                    OCDisclosureChevron(open: open)
                }
                .font(.subheadline).foregroundStyle(palette.muted)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(open ? "Hides the details" : "Shows the details")
            .accessibilityIdentifier("conversation.event." + message.type)
            if open, let facts = (update.map { OCMessagePanel.update(message, $0) } ?? .details(message)).facts {
                OCActivityFactsView(facts: facts)
            }
        }
        .padding(.horizontal, 8)
        .ocKeepsInView(open: open)
    }
}

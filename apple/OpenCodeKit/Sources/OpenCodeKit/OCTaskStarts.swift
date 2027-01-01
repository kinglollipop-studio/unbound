import SwiftUI

/// Tasks the owner just started. The conversation shows them from the tap on, before OpenCode has answered.
@MainActor @Observable
final class OCTaskStarts {
    struct Start: Identifiable, Equatable, Sendable {
        /// The new task's own ID, which the app or the check-in plugin chose before asking OpenCode.
        let id: String
        let parentID: String
        let title: String
        let at: Date
        /// The reply that offered it.
        var replyID: String?
        var problem: String?
    }

    private(set) var all: [Start] = []
    /// Tasks OpenCode has listed since. One that is missing later was deleted or archived.
    private var listed: Set<String> = []
    @ObservationIgnored private var running: Set<String> = []
    @ObservationIgnored private var work: [String: @MainActor () async throws -> Void] = [:]
    /// The original error, kept so callers can tell a refusal from a lost receipt or offline failure.
    @ObservationIgnored private var failures: [String: any Error] = [:]

    func contains(_ id: String) -> Bool { all.contains { $0.id == id } }
    func offered(by messageID: String) -> Bool { all.contains { $0.replyID == messageID } }

    func shown(in parentID: String, children: [OCSession]) -> [Start] {
        all.filter { start in
            guard start.parentID == parentID else { return false }
            if let child = children.first(where: { $0.id == start.id }) { return child.archivedAt == nil }
            return !listed.contains(start.id)
        }
    }

    func note(_ children: [OCSession]) {
        let found = Set(children.map(\.id)).intersection(all.map(\.id))
        if !found.isSubset(of: listed) { listed.formUnion(found) }
    }

    func note(_ id: String) {
        if all.contains(where: { $0.id == id }) { listed.insert(id) }
    }

    /// Adds the task at once, then asks OpenCode. A failed start stays, with its reason, until it is tried again or put away.
    @discardableResult
    func run(_ start: Start, _ body: @escaping @MainActor () async throws -> Void) async -> Bool {
        guard !running.contains(start.id) else { return false }
        work[start.id] = body
        failures[start.id] = nil
        if let index = all.firstIndex(where: { $0.id == start.id }) { all[index].problem = nil }
        else { all.append(start) }
        return await attempt(start.id)
    }

    @discardableResult
    func retry(_ id: String) async -> Bool {
        guard !running.contains(id), let index = all.firstIndex(where: { $0.id == id }) else { return false }
        failures[id] = nil
        all[index].problem = nil
        return await attempt(id)
    }

    func forget(_ id: String) {
        guard !running.contains(id) else { return }
        all.removeAll { $0.id == id }
        work[id] = nil
        failures[id] = nil
    }

    func failure(for id: String) -> (any Error)? { failures[id] }

    private func attempt(_ id: String) async -> Bool {
        guard let body = work[id] else { return false }
        running.insert(id)
        defer { running.remove(id) }
        do {
            try await body()
            work[id] = nil
            failures[id] = nil
            return true
        } catch {
            failures[id] = error
            if let index = all.firstIndex(where: { $0.id == id }) { all[index].problem = OCServerSelection.explain(error) }
            return false
        }
    }
}

extension OCSession {
    static let ownerStartKey = "unbound.ownerStart"

    /// The owner started this task with a button. Its own ID is the value, because a task's helpers copy its metadata.
    var startedByOwner: Bool { parentID != nil && raw["metadata"][Self.ownerStartKey].string == id }

    /// OpenCode replaces metadata as a whole, so every other key is carried over.
    func metadata(ownerStarted task: String) -> OCValue {
        var values = raw["metadata"].object
        values[Self.ownerStartKey] = .string(task)
        return .object(values)
    }
}

extension OCWorkspace {
    /// Shows a task in its conversation at once and starts it.
    @discardableResult
    func start(_ id: String, title: String, in parentID: String, replyID: String? = nil,
               _ body: @escaping @MainActor () async throws -> Void) async -> Bool {
        // This device's clock can be behind the server's. The task still comes after what is there.
        let last = thread?.id == parentID ? thread?.rows.last?.createdAt : nil
        let start = OCTaskStarts.Start(id: id, parentID: parentID, title: title,
                                       at: max(Date.now, last ?? .distantPast), replyID: replyID)
        let started = await starts.run(start, body)
        if started { await readStarted(id, in: parentID) }
        return started
    }

    /// Starts what a check-in suggested. The text is only sent when the owner changed it.
    @discardableResult
    func start(_ card: OCProactive.Suggestion, prompt: String? = nil,
               onConfirmed: @escaping @MainActor () -> Void = {}) async -> Bool {
        guard isOnline else { return false }
        return await start(card.childSessionID, title: card.title, in: card.channelID) { [weak self] in
            guard let self else { throw CancellationError() }
            try await OCProactiveClient(api: api).perform(.start, on: card, prompt: prompt)
            onConfirmed()
            // Concurrent starts can receive the same receipt even if their edits differ.
            if let prompt, let expected = card.deliveredPrompt(for: prompt),
               let message = try? await client.message(card.childSessionID, messageID: card.promptMessageID),
               message.type == "user", message.text == expected {
                proposals.clearDraft(for: card, matching: prompt)
            }
            await markOwnerStarted(card.childSessionID)
        }
    }

    /// A task typed under Tasks. A failure is said there, where its text and Try again are.
    func start(_ launch: OCTaskLaunch) async throws {
        let client = client
        guard await start(launch.sessionID, title: launch.title, in: launch.parentID, { try await launch.submit(client) }) else {
            let problem = starts.all.first { $0.id == launch.sessionID }?.problem
            let failure = starts.failure(for: launch.sessionID)
            starts.forget(launch.sessionID)
            if let failure { throw failure }
            throw OCError(problem ?? String(localized: "The task couldn’t be started."))
        }
    }

    func retryStart(_ start: OCTaskStarts.Start) async {
        if await starts.retry(start.id) { await readStarted(start.id, in: start.parentID) }
    }

    private func readStarted(_ id: String, in parentID: String) async {
        taskInventory.changed([id])
        reloadTasks()
        refreshSuggestions()
        guard let parent = openThread(parentID) else { starts.note(id); return }
        async let child = parent.confirmStartedChild(id)
        await parent.synchronize()
        if await child { starts.note(id) }
    }

    /// The check-in plugin makes the task itself, so the mark comes afterwards.
    /// Without it the task only loses its place in the conversation after the app restarts.
    func markOwnerStarted(_ id: String) async {
        _ = try? await changeMetadata(of: id) { $0.startedByOwner ? nil : $0.metadata(ownerStarted: id) }
    }
}

/// Where the tasks that the owner started go in a conversation, one row each.
struct OCStartedTasks {
    struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let session: OCSession?
        /// Set until the app is opened again. It holds a failure and what to try again.
        let start: OCTaskStarts.Start?
    }

    private(set) var rows: [OCPlacedSuggestions.Place: [Row]] = [:]
    /// What the new task told this conversation right away, and its bare "finished" lines. The row says it already.
    private(set) var folded: Set<String> = []

    /// Every placed task with its start, so a message still waiting its turn is judged like one that arrived.
    private var begun: [String: Begun] = [:]

    private struct Begun {
        let at: Date
        let session: OCSession?
    }

    private struct Placed {
        let at: Date
        let row: Row
        let place: OCPlacedSuggestions.Place
    }

    /// How long a message from a new task still belongs to its start. One that comes later can hold news.
    private static let settling: TimeInterval = 120

    init(starts: [OCTaskStarts.Start], children: [OCSession], messages: [OCMessage], hasEarlier: Bool,
         keeping: Set<String> = [], gaps: Set<String> = []) {
        let known = Set(starts.map(\.id))
        var placed: [Placed] = []
        func add(_ at: Date, _ row: Row) {
            begun[row.id] = Begun(at: at, session: row.session)
            guard let place = OCPlacedSuggestions.place(at, in: messages, hasEarlier: hasEarlier) else { return }
            placed.append(Placed(at: at, row: row, place: place))
        }
        for start in starts {
            let session = children.first { $0.id == start.id }
            guard session?.archivedAt == nil else { continue }
            add(session?.createdAt ?? start.at,
                Row(id: start.id, title: session?.displayName ?? start.title, session: session, start: start))
        }
        for session in children where session.startedByOwner && session.archivedAt == nil && !known.contains(session.id) {
            guard let at = session.createdAt else { continue }
            add(at, Row(id: session.id, title: session.displayName, session: session, start: nil))
        }
        placed.sort { $0.at == $1.at ? $0.row.id < $1.row.id : $0.at < $1.at }
        for place in Set(placed.map(\.place)) {
            let tasks = Set(placed.filter { $0.place == place }.map(\.row.id))
            let next = switch place {
            case .top: messages.startIndex
            case .after(let id): (messages.firstIndex { $0.id == id } ?? messages.endIndex - 1) + 1
            }
            for message in messages[next...] {
                guard !gaps.contains(message.id), !keeping.contains(message.id), repeats(message, tasks) else { break }
                folded.insert(message.id)
            }
        }
        // A task started after a line that is folded now belongs with the row that took its place.
        for item in placed {
            var place = item.place
            while case .after(let id) = place, folded.contains(id) {
                let index = messages.firstIndex { $0.id == id } ?? 0
                place = index > 0 ? .after(messages[index - 1].id) : .top
            }
            rows[place, default: []].append(item.row)
        }
    }

    /// Whether the row already says what this message does. `raw` can still be waiting its turn.
    func echoes(_ raw: OCValue, text: String?, sentAt: Date?) -> Bool {
        guard let sender = OCMessageSender.origin(raw)?.id, let task = begun[sender], let sentAt,
              sentAt.timeIntervalSince(task.at) < Self.settling else { return false }
        // A question needs someone's answer.
        if text?.contains("?") == true { return false }
        guard let session = task.session, session.outcome != nil || session.idleAt != nil else { return true }
        guard session.outcome == "succeeded" else { return false }
        // A task that wrote here and ended moments later passed its work on. The owner should see that.
        return session.idleAt.map { $0.timeIntervalSince(task.at) >= Self.settling } ?? true
    }

    private func repeats(_ message: OCMessage, _ tasks: Set<String>) -> Bool {
        switch message.type {
        case "user":
            guard let sender = OCMessageSender.origin(message.raw)?.id, tasks.contains(sender) else { return false }
            return echoes(message.raw, text: message.text, sentAt: message.createdAt)
        case "synthetic":
            let source = message.raw["metadata"]
            guard source["source"].string == "subagent", let child = source["childID"].string else { return false }
            return tasks.contains(child)
        default:
            return false
        }
    }
}

struct OCStartedTaskRow: View {
    let row: OCStartedTasks.Row
    let workspace: OCWorkspace
    let thread: OCThread
    let linked: Bool
    let open: (OCSession) -> Void
    @Environment(\.duetPalette) private var palette

    /// Nil until OpenCode has begun it.
    static func status(_ row: OCStartedTasks.Row, active: Bool, hasDecision: Bool, work: OCTaskWork) -> OCTaskStatus? {
        guard let session = row.session else { return nil }
        let status = OCTaskStatus(session: session, active: active, hasDecision: hasDecision, work: work)
        return status == .idle && row.start != nil ? nil : status
    }

    static func state(_ row: OCStartedTasks.Row, status: OCTaskStatus?, work: OCTaskWork, connected: Bool) -> String {
        guard let session = row.session else { return String(localized: "Starting…") }
        // Offline, a task that was still going may have moved on since.
        if !connected, status?.finished != true { return String(localized: "Waiting for OpenCode") }
        guard let status else { return String(localized: "Starting…") }
        return status.label(for: session, work: work)
    }

    static func ringStatus(_ row: OCStartedTasks.Row, status: OCTaskStatus?, connected: Bool) -> OCTaskStatus {
        if !connected, row.session != nil, status == nil || status == .working { return .idle }
        return status ?? .working
    }

    static func showsStart(status: OCTaskStatus?, connected: Bool, linked: Bool) -> Bool {
        status != .done || !connected || !linked
    }

    var body: some View {
        let work = row.session.map { workspace.taskWork($0) } ?? OCTaskWork()
        let active = workspace.transcriptTaskActive(row.id, active: thread.active.contains(row.id), connected: thread.connected)
        let status = Self.status(row, active: active,
                                 hasDecision: workspace.waitingTasks.contains { $0.task.id == row.id }
                                     || workspace.taskDecisionOwners.contains(row.id), work: work)
        // After an unclear answer the task can turn out to be running. Then nothing went wrong.
        if status == nil, let start = row.start, let problem = start.problem {
            failure(start, problem)
        } else if Self.showsStart(status: status, connected: thread.connected, linked: linked) {
            Button {
                if let session = row.session { open(session) }
            } label: {
                HStack(spacing: 11) {
                    OCTaskRing(status: Self.ringStatus(row, status: status, connected: thread.connected), work: work, size: 22)
                    words(row.title, Self.state(row, status: status, work: work, connected: thread.connected))
                    if row.session != nil {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .foregroundStyle(palette.muted).accessibilityHidden(true)
                    }
                }
                .modifier(Frame())
            }
            .buttonStyle(.plain)
            .disabled(row.session == nil)
            .accessibilityElement(children: .combine)
            .accessibilityHint(row.session == nil ? "" : "Opens the task")
            .accessibilityIdentifier("chat.started." + row.id)
        }
    }

    private func words(_ title: String, _ line: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
            Text(verbatim: line).font(.footnote).foregroundStyle(palette.muted)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func failure(_ start: OCTaskStarts.Start, _ problem: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: "exclamationmark.circle").font(.title3).foregroundStyle(palette.warn).accessibilityHidden(true)
                words(String(localized: "Couldn’t start “\(start.title)”"), problem)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 8) {
                OCCardButton("Dismiss", .quiet) { workspace.starts.forget(start.id) }
                    .accessibilityIdentifier("chat.started.dismiss")
                OCCardButton("Try again", .main) { Task { await workspace.retryStart(start) } }
                    .disabled(!workspace.isOnline)
                    .accessibilityIdentifier("chat.started.retry")
            }
        }
        .modifier(Frame())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.started.failed")
    }

    private struct Frame: ViewModifier {
        @Environment(\.duetPalette) private var palette

        func body(content: Content) -> some View {
            content
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(palette.border).allowsHitTesting(false) }
                .contentShape(RoundedRectangle(cornerRadius: 18))
        }
    }
}

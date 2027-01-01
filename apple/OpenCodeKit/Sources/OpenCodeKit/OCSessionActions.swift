import SwiftUI

extension OCWorkspace {
    /// Writes one mark and keeps everything else that is saved with the conversation.
    /// Returns the conversation as it was before, and writes nothing when there is nothing to change.
    @discardableResult
    func changeMetadata(of id: String, _ change: (OCSession) -> OCValue?) async throws -> OCSession {
        await OCMetadataWrites.shared.begin(id)
        defer { Task { await OCMetadataWrites.shared.end(id) } }
        let current = try await client.session(id)
        if let metadata = change(current) { try await update(current, fields: ["metadata": metadata]) }
        return current
    }

    /// Clears the unread mark on the server, so every device agrees.
    func markRead(_ sessions: [OCSession]) async throws {
        defer { reloadTasks() }
        for session in sessions where session.needsReview || session.hasUnseenReply {
            if session.isKeptOpen {
                try await changeMetadata(of: session.id) { $0.metadata(keptOpen: false) }
            }
            if let write = clearUnreadMark(session) { try await write.value }
            guard let idle = session.raw["time"]["idle"].int else { continue }
            _ = try await api.send("POST", "/api/session/" + OCAPI.segment(session.id) + "/view",
                                   body: ["idle": .number(Decimal(idle))])
            taskInventory.changed([session.id])
        }
        await refresh()
    }

    /// Shows the unread dot on every device until the owner opens the conversation again.
    func markUnread(_ session: OCSession) -> Task<Void, Error> {
        writeUnreadMark(session.id, marked: true)
    }

    @discardableResult
    func clearUnreadMark(_ session: OCSession) -> Task<Void, Error>? {
        guard session.isMarkedUnread || unreadWrites[session.id] != nil else { return nil }
        return writeUnreadMark(session.id, marked: false)
    }

    private func writeUnreadMark(_ id: String, marked: Bool) -> Task<Void, Error> {
        // Record the tap before starting any work so a quick reopen goes after the mark.
        let previous = unreadWrites[id]?.task
        let key = UUID()
        let task = Task<Void, Error> {
            if let previous { _ = await previous.result }
            defer {
                if unreadWrites[id]?.key == key { unreadWrites[id] = nil }
                reloadTasks()
            }
            try await changeMetadata(of: id) { current in
                if current.isMarkedUnread == marked { return nil }
                return current.metadata(markedUnread: marked)
            }
        }
        unreadWrites[id] = (key, task)
        return task
    }

    /// Closes a task for good, even when steps were left.
    func markDone(_ session: OCSession) async throws {
        defer { reloadTasks() }
        let current = try await changeMetadata(of: session.id) { $0.metadataMarkedDone }
        if current.hasNewReply, let idle = current.raw["time"]["idle"].int {
            _ = try await api.send("POST", "/api/session/" + OCAPI.segment(session.id) + "/view",
                                   body: ["idle": .number(Decimal(idle))])
            taskInventory.changed([session.id])
        }
    }

    enum TaskContinuation: Equatable {
        case sending
        case awaitingRead(ticket: UUID, messageID: String)
        case retry(String)
    }

    struct TaskRun: Sendable {
        let session: OCSession
        let active: Bool
    }

    func isContinuingTask(_ id: String) -> Bool {
        switch taskContinuations[id] {
        case .sending, .awaitingRead: true
        case .retry, nil: false
        }
    }

    func continuationRead(for id: String) -> UUID? {
        guard case .awaitingRead(let ticket, _) = taskContinuations[id] else { return nil }
        return ticket
    }

    func readTaskRun(_ id: String, confirmationRevision: UInt64? = nil, pulling: Bool = false) async throws -> TaskRun {
        // A pull needs a read started after the gesture, even if Chat was already confirming.
        if pulling, let read = continuationReads[id] {
            _ = await read.task.result
            try Task.checkCancellation()
        }
        if let read = readContinuation(for: id) { return try await read.value }
        // Only the invalidation caused by confirmation itself can use that result.
        if !pulling, let confirmedTaskRun, confirmationRevision == taskRevision, confirmedTaskRun.revision == taskRevision,
           confirmedTaskRun.run.session.id == id, confirmedTaskRun.run.active == active.contains(id) {
            return confirmedTaskRun.run
        }
        if confirmedTaskRun?.run.session.id == id { confirmedTaskRun = nil }
        async let session = client.session(id)
        async let activity = client.active()
        let (row, running) = try await (session, activity)
        return TaskRun(session: row, active: running[id] != nil)
    }

    func readContinuation(for id: String, retryDelay: Duration = .seconds(2)) -> Task<TaskRun, Error>? {
        guard !Task.isCancelled, isOnline, case .awaitingRead(let ticket, let messageID) = taskContinuations[id] else { return nil }
        if let read = continuationReads[id], read.ticket == ticket, !read.task.isCancelled { return read.task }
        let epoch = taskConnectionEpoch
        // Chat and Details can both be open, and closing either must leave the read running.
        let read = Task<TaskRun, Error> {
            defer {
                if !Task.isCancelled, continuationReads[id]?.ticket == ticket { continuationReads[id] = nil }
            }
            return try await confirmContinuation(for: id, ticket: ticket, messageID: messageID, epoch: epoch, retryDelay: retryDelay)
        }
        continuationReads[id] = (ticket, read)
        return read
    }

    private func confirmContinuation(for id: String, ticket: UUID, messageID: String, epoch: UInt64,
                                     retryDelay: Duration) async throws -> TaskRun {
        func checkTicket() throws {
            try Task.checkCancellation()
            guard isOnline, taskConnectionEpoch == epoch, continuationRead(for: id) == ticket else { throw CancellationError() }
        }

        var readError: String?
        while true {
            try checkTicket()
            let revision = taskRevision
            do {
                let session = try await client.session(id)
                try checkTicket()
                let running = try await readActivity().contains(id)
                let queued = try await continuationQueued(id, messageID: messageID)
                let admitted: Bool
                if running {
                    // Another device can be running this task while our prompt is still queued.
                    admitted = !queued
                } else if queued {
                    // A queued prompt is already accepted, even while no run is active yet.
                    admitted = true
                } else {
                    admitted = try await continuationRecorded(id, messageID: messageID)
                }
                try checkTicket()
                let run = TaskRun(session: session, active: active.contains(id))
                acceptSession(session)
                taskContinuations[id] = admitted ? nil : .retry(messageID)
                if let readError, let thread = openThread(id), thread.error == readError { thread.error = nil }
                let current = revision == taskRevision
                reloadTasks()
                if current { confirmedTaskRun = (taskRevision, run) }
                return run
            } catch {
                try checkTicket()
                let issue = OCServerSelection.explain(error)
                openThread(id)?.error = issue
                if (error as? OCError)?.status == 404 {
                    taskContinuations[id] = nil
                    reloadTasks()
                    throw error
                }
                // A workspace-owned read can outlive both views. Retry once, then wait for a tap.
                if readError != nil {
                    taskContinuations[id] = .retry(messageID)
                    throw error
                }
                readError = issue
                if retryDelay > .zero { try await Task.sleep(for: retryDelay) }
            }
        }
    }

    private func continuationQueued(_ id: String, messageID: String) async throws -> Bool {
        try await client.inbox(id).contains { $0["id"].string == messageID }
    }

    private func continuationRecorded(_ id: String, messageID: String) async throws -> Bool {
        do {
            _ = try await client.message(id, messageID: messageID)
            return true
        } catch let error as OCError where error.status == 404 {
            return false
        }
    }

    /// A read started after the prompt attempt must finish before another tap can send.
    func continueTask(_ id: String) async throws {
        guard isOnline, !isContinuingTask(id), !active.contains(id) else { return }
        let previous = taskContinuations[id]
        let epoch = taskConnectionEpoch
        var next = previous
        taskContinuations[id] = .sending
        defer {
            if taskContinuations[id] == .sending { taskContinuations[id] = next }
            if next != previous { reloadTasks() }
        }
        var messageID = OCSessionClient.newMessageID()
        if case .retry(let retryID) = previous {
            // Check the inbox first so a prompt promoted between reads still shows up in history.
            if try await continuationQueued(id, messageID: retryID) {
                throw OCError(String(localized: "Continue is already queued."))
            }
            if try await continuationRecorded(id, messageID: retryID) {
                // The earlier Continue was delivered after its receipt was lost. This tap settles it.
                next = nil
                return
            }
            messageID = retryID
            guard taskConnectionEpoch == epoch, taskContinuations[id] == .sending else { return }
            let running = try await readActivity()
            guard !running.contains(id), !active.contains(id), taskContinuations[id] == .sending,
                  taskConnectionEpoch == epoch else { return }
        }
        // A receipt can arrive while the prompt is still queued.
        next = .awaitingRead(ticket: UUID(), messageID: messageID)
        try await client.send(id, messageID: messageID,
                              text: String(localized: "Continue where you stopped and finish the steps that are left."))
    }

    /// Stops the reply and everything that still runs for it in the background.
    /// A project's helpers are tasks of their own and keep running.
    /// In the open chat, use the same inbox recovery as its Stop button.
    func stopTask(_ session: OCSession, includeMedia: Bool = true, goesOn: Bool = false, recoveringIn thread: OCThread? = nil) async throws {
        defer {
            taskInventory.changed([session.id])
            reloadTasks()
        }
        let owned = taskWork(session).own(of: session)
        var failures: [String] = [], jobFailure: Error?
        for job in (includeMedia ? owned : owned.withoutMedia).jobs {
            do { try await api.send("POST", "/api/experimental/job/" + OCAPI.segment(job.id) + "/cancel") }
            catch let error as OCError where error.status == 404 { continue } // It ended by itself.
            catch { jobFailure = jobFailure ?? error }
        }
        // The reply stops last, because work that ends can still wake the task.
        do {
            if let thread, thread.id == session.id { try await thread.stopReply() }
            else { _ = try await client.abort(session.id, resume: goesOn ? true : nil) }
        }
        catch { failures.append("Couldn’t confirm the reply stopped. \(OCServerSelection.explain(error))") }
        if let jobFailure {
            failures.append("Couldn’t confirm all background work stopped. \(OCServerSelection.explain(jobFailure))")
        }
        if !failures.isEmpty { throw OCError(failures.joined(separator: "\n")) }
    }

    /// Keeps a finished task open for the owner until it runs again or they mark it as done.
    func keepOpen(_ session: OCSession) async throws {
        defer { reloadTasks() }
        try await changeMetadata(of: session.id) { $0.canKeepOpen ? $0.metadata(keptOpen: true) : nil }
    }

    /// A channel's dot covers its own reply and its finished tasks.
    func markChannelRead(_ channel: OCSession) async throws {
        let tasks = taskDirectory?.tasks.filter {
            $0.channel.id == channel.id && $0.id != channel.id && $0.status != .working
        }.map(\.session) ?? []
        try await markRead([channel] + tasks)
    }

    func rename(_ session: OCSession, to name: String) async throws {
        try checkRename(session)
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw OCError("Enter a name.") }
        renamingSessions.insert(session.id)
        defer { renamingSessions.remove(session.id) }
        try await update(session, fields: ["title": .string(title)])
        reloadTasks()
    }

    func renameText(for session: OCSession) -> String {
        renameDrafts[session.id] ?? session.displayName
    }

    func discardRenameDraft(for session: OCSession) {
        guard !renamingSessions.contains(session.id) else { return }
        renameDrafts[session.id] = nil
    }

    func renameFromAlert(_ session: OCSession, to name: String) async throws {
        try checkRename(session)
        renameDrafts[session.id] = name
        if name != session.displayName { try await rename(session, to: name) }
        if renameDrafts[session.id] == name { discardRenameDraft(for: session) }
    }

    private func checkRename(_ session: OCSession) throws {
        guard !renamingSessions.contains(session.id) else { throw OCError("A rename is already in progress.") }
    }
}

/// Asks for a new name in place, and keeps what was typed when the server refuses.
private struct OCRenameSession: ViewModifier {
    let workspace: OCWorkspace
    @Binding var session: OCSession?
    let failed: (String) -> Void
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .onChange(of: session?.id, initial: true) { _, _ in
                if let session { name = workspace.renameText(for: session) }
            }
            .alert("Rename", isPresented: Binding(get: { session != nil }, set: { if !$0 { session = nil } }),
                   presenting: session) { target in
                TextField("Name", text: $name).accessibilityIdentifier("session.rename.name")
                Button("Cancel", role: .cancel) { workspace.discardRenameDraft(for: target) }
                Button("Rename") {
                    let title = name
                    Task {
                        do { try await workspace.renameFromAlert(target, to: title) }
                        catch { failed(OCServerSelection.explain(error)) }
                    }
                }
                .disabled(workspace.renamingSessions.contains(target.id))
            }
    }
}

extension View {
    func ocRename(_ session: Binding<OCSession?>, in workspace: OCWorkspace, failed: @escaping (String) -> Void) -> some View {
        modifier(OCRenameSession(workspace: workspace, session: session, failed: failed))
    }
}

import Foundation

/// Evidence for an idle child conversation, never a timer that runs work on the device.
enum OCTaskWait: Sendable, Equatable {
    case schedule(Date)
    case ledger(reason: String?, until: Date?)

    func label(at now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> String {
        switch self {
        case .schedule(let date):
            guard date > now else { return String(localized: "Waiting") }
            let time = date.formatted(date: .omitted, time: .shortened)
            if calendar.isDate(date, inSameDayAs: now) { return String(localized: "Continues at \(time)") }
            let day = date.formatted(date: .abbreviated, time: .omitted)
            return String(localized: "Continues \(day) at \(time)")
        case .ledger(let reason, let until):
            if let reason { return String(localized: "Waits for \(reason)") }
            if let until, calendar.startOfDay(for: until) > calendar.startOfDay(for: now) {
                let day = until.formatted(date: .abbreviated, time: .omitted)
                return String(localized: "Waits until \(day)")
            }
            return String(localized: "Waiting")
        }
    }
}

/// Stock 2.6.7 has no automation change event. On its existing session stream,
/// a direct tool's name is on input.started; success only carries the call ID.
struct OCTaskScheduleEvents {
    private struct Call: Hashable {
        let session: String
        let id: String
    }
    private var pending: Set<Call> = []

    mutating func changed(_ kind: String, _ data: OCValue) -> Bool {
        switch kind {
        case "server.connected":
            pending.removeAll()
            return false
        case "session.tool.input.started", "session.tool.success", "session.tool.failed":
            break
        default: return false
        }
        let call = data["sessionID"].string.flatMap { session in data["id"].string.map { Call(session: session, id: $0) } }
        if kind == "session.tool.input.started" {
            if let call, let name = data["name"].string, Self.mutates(name) {
                if pending.count >= 128 { pending.removeAll() }
                pending.insert(call)
            }
            return false
        }
        if let call, pending.remove(call) != nil, kind == "session.tool.success", data["executed"].bool != false {
            return true
        }
        // Code Mode can successfully mutate a schedule before a later call fails.
        return data["metadata"]["toolCalls"].array.contains { row in
            guard let call = OCInnerCall(raw: row) else { return false }
            return call.completed && Self.mutates(call.tool)
        }
    }

    private static func mutates(_ name: String) -> Bool {
        ["create", "update", "pause", "resume", "delete"].contains { verb in
            name == "automation_\(verb)" || name == "automation.\(verb)"
        }
    }
}

struct OCTaskWaits {
    private var dueByChild: [String: [Date]] = [:]
    private var plans: [String: [String: OCTaskWait]] = [:]
    private(set) var staleUntil: Date?
    var hasEvidence: Bool { !dueByChild.isEmpty || !plans.isEmpty }

    /// A failed/partial reply isn't evidence that a schedule went away. Bound the grace
    /// from the first failure, not from every request that fails after it.
    mutating func accept(schedules: [OCScheduleItem]?, now: Date) {
        guard let schedules else {
            if !dueByChild.isEmpty, staleUntil == nil { staleUntil = now.addingTimeInterval(15) }
            return
        }
        staleUntil = nil
        dueByChild.removeAll(keepingCapacity: true)
        for row in schedules {
            // `sessionID` names the creator, not the destination. A reply to the
            // parent (or a new subagent) is not a continuation of the existing child.
            guard row.status == "active", row.sendsPrompt, row.raw["trigger"]["type"].string == "at",
                  let owner = row.sessionID, row.raw["action"]["to"]["session"].string == owner,
                  let date = row.next, date > now else { continue }
            dueByChild[owner, default: []].append(date)
        }
    }

    func timers(at now: Date) -> [String: Date] {
        guard staleUntil.map({ now < $0 }) ?? true else { return [:] }
        return dueByChild.compactMapValues { $0.lazy.filter { $0 > now }.min() }
    }

    func nextDeadline(after now: Date) -> Date? {
        let due = timers(at: now).values.min()
        guard let staleUntil, staleUntil > now, let due else { return due }
        return min(due, staleUntil)
    }

    mutating func retireTimers(at now: Date) {
        if let staleUntil, staleUntil <= now {
            dueByChild.removeAll()
        } else {
            dueByChild = dueByChild.compactMapValues { dates in
                let future = dates.filter { $0 > now }
                return future.isEmpty ? nil : future
            }
        }
    }

    mutating func keepPlan(_ plan: OCPlan?, in folder: String) {
        plans[folder] = plan.flatMap { $0.taskWaits.isEmpty ? nil : $0.taskWaits }
    }

    func evidence(for taskFolders: [String: String], at now: Date) -> [String: OCTaskWait] {
        let timers = timers(at: now)
        return taskFolders.reduce(into: [:]) { waits, pair in
            waits[pair.key] = timers[pair.key].map(OCTaskWait.schedule) ?? plans[pair.value]?[pair.key]
        }
    }
}

/// Separate from task inventory so a slow or unsupported optional read can't
/// hold up the list, chat, or the existing widget counts.
extension OCWorkspace {
    func readTaskSchedules(_ read: OCProjectWork.ScheduleRead) async {
        guard isCurrentTaskScheduleRead(read) else { return }
        let result = try? await OCScheduleItem.read(api)
        guard isCurrentTaskScheduleRead(read) else { return }
        let now = Date.now
        taskWaits.accept(schedules: result, now: now)
        if let result {
            if taskSchedules != result { taskSchedules = result }
            taskScheduleLoad = .loaded(read)
        } else {
            taskScheduleLoad = .failed
        }
        refreshTaskWaits(now: now)
    }

    private func isCurrentTaskScheduleRead(_ read: OCProjectWork.ScheduleRead) -> Bool {
        !Task.isCancelled && !sceneInBackground && isOnline
            && read == OCProjectWork.ScheduleRead(workspace: self, enabled: true)
    }

    struct TaskWaitPlanRead: Equatable {
        struct Receipt: Equatable {
            let epoch: UInt64
            let config: UInt64
            let change: UInt64?
        }
        let folders: [String: Receipt]

        @MainActor init(workspace: OCWorkspace) {
            folders = Dictionary(uniqueKeysWithValues: workspace.taskWaitPlanFolders.map { folder in
                (folder, Receipt(epoch: workspace.taskConnectionEpoch, config: workspace.taskWaitPlanConfig,
                                 change: workspace.taskWaitPlanChanges[folder]))
            })
        }
    }

    func readTaskWaitPlans(_ read: TaskWaitPlanRead) async {
        for (folder, receipt) in read.folders.sorted(by: { $0.key < $1.key }) {
            guard !Task.isCancelled, !sceneInBackground, isOnline, receipt.epoch == taskConnectionEpoch else { return }
            guard receipt.config == taskWaitPlanConfig, receipt.change == taskWaitPlanChanges[folder],
                  taskWaitPlanFolders.contains(folder), taskWaitPlanReads[folder] != receipt else { continue }
            if await readPlan(folder, waitForPlugin: false) { taskWaitPlanReads[folder] = receipt }
        }
    }

    func taskDirectoryWithWaits(_ directory: OCTaskDirectory, now: Date = .now) -> OCTaskDirectory {
        guard taskWaits.hasEvidence else { return directory.applying([:]) }
        let folders = Dictionary(uniqueKeysWithValues: directory.tasks.lazy
            .filter { $0.session.parentID != nil }.map { ($0.id, $0.channel.directory ?? "") })
        return directory.applying(taskWaits.evidence(for: folders, at: now))
    }

    func refreshTaskWaits(now: Date = .now) {
        taskWaits.retireTimers(at: now)
        let deadline = taskWaits.nextDeadline(after: now)
        if taskWaitDeadline != deadline { taskWaitDeadline = deadline }
        guard let taskDirectory else { return }
        let updated = taskDirectoryWithWaits(taskDirectory, now: now)
        if updated != taskDirectory { self.taskDirectory = updated }
    }

    func updatePlanWaitFolders(_ directory: OCTaskDirectory, scope: OCTaskLocationScope) {
        let selected = activeID.flatMap { directory.channel(for: $0)?.directory }
        let folders = Set(directory.tasks.lazy.filter { $0.session.parentID != nil }.compactMap { task -> String? in
            guard let folder = task.channel.directory, !folder.isEmpty,
                  folder == selected || scope.loadedLocal?.contains(folder) == true else { return nil }
            return folder
        })
        // Only read the selected or already-open location. A task's worktree
        // does not own its channel's ledger and needn't be opened to read it.
        if taskWaitPlanFolders != folders { taskWaitPlanFolders = folders }
    }
}

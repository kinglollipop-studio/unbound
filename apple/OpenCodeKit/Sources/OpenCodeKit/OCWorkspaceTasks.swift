import SwiftUI

extension OCSession {
    func viewed(through idle: Int) -> OCSession {
        guard idle > (raw["time"]["viewed"].int ?? 0) else { return self }
        var updated = raw
        updated["time"]["viewed"] = .number(Decimal(idle))
        return (try? OCSession(raw: updated)) ?? self
    }

    /// A new reply, or a conversation the owner marked unread to come back to.
    var hasUnseenReply: Bool { hasNewReply || isMarkedUnread }

    /// OpenCode's own read state: a reply ended after the owner last looked.
    var hasNewReply: Bool {
        guard archivedAt == nil, let idle = raw["time"]["idle"].int else { return false }
        return idle > (raw["time"]["viewed"].int ?? 0) && !isSettled
    }

    /// The coordinator already told the owner how this task ended, or stopped it on purpose.
    /// Our plugin writes down which end it meant, so a task that runs again opens again.
    var isSettled: Bool {
        guard parentID != nil, !isKeptOpen, let idle = raw["time"]["idle"].int,
              let settled = raw["metadata"]["unbound.resolved"].int else { return false }
        return settled >= idle
    }

    /// The owner said this result isn't done yet. The mark names the end it was
    /// put on, so a later run is judged on its own.
    var isKeptOpen: Bool {
        guard parentID != nil, archivedAt == nil, let idle = raw["time"]["idle"].int,
              let kept = raw["metadata"][Self.keepOpenKey].int else { return false }
        return kept >= idle
    }

    /// A finished task waits for review until the owner has read it, or for as long as they keep it open.
    /// Marked unread, even a task they closed comes back until they open it again.
    var needsReview: Bool { isMarkedUnread || !isMarkedDone && (hasNewReply || isKeptOpen) }

    /// When this task last ended, or when it was made if it never ran.
    private var endMark: Int? { raw["time"]["idle"].int ?? raw["time"]["created"].int }

    /// The owner said this is finished, whatever steps were left. A later run opens it again.
    var isMarkedDone: Bool {
        guard parentID != nil, archivedAt == nil, let end = endMark,
              let done = raw["metadata"][Self.doneKey].int else { return false }
        return done >= end
    }

    /// OpenCode's read state only moves forward, so the owner's own mark is kept beside it.
    /// It names the end it was put on. A later reply is unread by itself until it is seen.
    var isMarkedUnread: Bool {
        guard archivedAt == nil, let end = endMark, let mark = raw["metadata"][Self.unreadKey].int else { return false }
        return mark >= end
    }

    var canKeepOpen: Bool {
        // A task that never ran has no end to keep open, but the owner can take back their own mark.
        isMarkedDone || parentID != nil && archivedAt == nil && outcome == "succeeded" && !isKeptOpen
            && raw["time"]["idle"].int != nil
    }

    static let keepOpenKey = "unbound.keepOpen"
    static let doneKey = "unbound.done"
    static let unreadKey = "unbound.unread"
    /// What the owner sets from the app, on any device.
    static let ownerKeys = [keepOpenKey, doneKey, unreadKey, OCSidebarPresentation.key]

    /// OpenCode replaces metadata as a whole, so every other key is carried over.
    func metadata(keptOpen: Bool) -> OCValue {
        var values = raw["metadata"].object
        values.removeValue(forKey: Self.keepOpenKey)
        if keptOpen {
            values.removeValue(forKey: Self.doneKey)
            if let idle = raw["time"]["idle"].int { values[Self.keepOpenKey] = .number(Decimal(idle)) }
        }
        return .object(values)
    }

    func metadata(markedUnread: Bool) -> OCValue {
        var values = raw["metadata"].object
        values.removeValue(forKey: Self.unreadKey)
        if markedUnread, let endMark { values[Self.unreadKey] = .number(Decimal(endMark)) }
        return .object(values)
    }

    var metadataMarkedDone: OCValue {
        var values = raw["metadata"].object
        values.removeValue(forKey: Self.keepOpenKey)
        values.removeValue(forKey: Self.unreadKey)
        if let endMark { values[Self.doneKey] = .number(Decimal(endMark)) }
        return .object(values)
    }
}

/// One current OpenCode snapshot feeds both the sidebar and the task panel.
extension OCWorkspace {
    func taskWork(_ session: OCSession) -> OCTaskWork { taskWork(session, running: active) }

    private func taskWork(_ session: OCSession, running: Set<String>) -> OCTaskWork {
        let known = taskSteps[session.id]
        let jobs = taskJobs[session.id] ?? []
        // Steps read while a task still ran say nothing about how it ended.
        let current = running.contains(session.id) || !jobs.isEmpty || known?.key.idle == session.idleAt
        return OCTaskWork(steps: current ? known?.steps ?? [] : [], jobs: jobs, cutOff: cutOffTasks.contains(session.id))
    }

    /// A task wrote a new checklist.
    func followSteps(of id: String, _ steps: [OCSessionTodo]) {
        guard var known = taskSteps[id], known.key.revert == .null, known.steps != steps else { return }
        known.steps = steps
        // The message that wrote it is newer than the last search.
        known.seen = nil
        taskSteps[id] = known
        if let updated = taskDirectory?.following(id, steps: steps) { taskDirectory = updated }
    }

    /// The dock covers all work that is still open. The sidebar's attention
    /// count is narrower and only describes actual questions and permissions.
    func openTaskCount(for session: OCSession) -> Int {
        guard session.archivedAt == nil else { return 0 }
        let root = taskDirectory?.channel(for: session.id) ?? session
        let pending = taskDecisionOwners.union([thread, shownOrigin].compactMap { $0?.waitingForUser == true ? $0?.id : nil })
        var ids = Set<String>()
        for task in taskDirectory?.tasks ?? [] where root.appearance.primary || task.channel.id == root.id {
            if task.isOpen || pending.contains(task.id) {
                ids.insert(task.id)
            }
        }
        for id in pending where id == root.id || (taskDirectory?.channel(for: id).map { root.appearance.primary || $0.id == root.id } ?? false) {
            ids.insert(id)
        }
        return ids.count
    }

    /// The conversations and tasks holding a question or approval, by name.
    var waitingTitles: [String] {
        var names = taskDirectory?.tasks.filter { $0.decision != nil }.map(\.title) ?? []
        for thread in [thread, shownOrigin].compactMap({ $0 }) where thread.waitingForUser && !names.contains(thread.session.sidebarTitle) {
            names.append(thread.session.sidebarTitle)
        }
        return names
    }

    func openLinkedTask(_ linked: OCSession) {
        // Beside an open task, the conversation it belongs to can open another.
        guard let thread = openThread(linked.parentID) else { return }
        // The transcript can hold the task as it was a few steps ago.
        let child = thread.childSessions.first {
            $0.id == linked.id && ($0.updatedAt ?? .distantPast) > (linked.updatedAt ?? .distantPast)
        } ?? linked
        let row = taskDirectory?.tasks.first { $0.id == child.id }
        let decision = row?.decision
        let work = taskWork(child)
        let record = OCTaskRecord(session: child, channel: row?.channel ?? thread.session,
                                  status: .init(session: child, active: active.contains(child.id), hasDecision: decision != nil, work: work),
                                  decision: decision, work: work, wait: row?.wait)
        openTask(record, fromBoard: false)
    }

    func serviceQuestionMayBelongElsewhere(_ form: OCValue, in thread: OCThread) -> Bool {
        // The sidebar can be showing archived chats while other conversations are working.
        let known = thread.childSessions + sessions + (taskDirectory?.channels ?? []) + (taskDirectory?.tasks.map(\.session) ?? [])
        return OCServiceQuestion.mayBelongElsewhere(form, shownIn: thread.session, sessions: known, active: active)
    }

    var selectedChannelID: String? {
        guard let selected else { return nil }
        return taskDirectory?.channel(for: selected.id)?.id ?? selected.parentID ?? selected.id
    }

    func attentionCount(for session: OCSession) -> Int {
        guard session.archivedAt == nil else { return 0 }
        let root = taskDirectory?.channel(for: session.id) ?? session
        // These are here before the server is. A worker that isn't known yet counts for its conversation.
        let approvals = pendingApprovals.values.map { approval in
            taskDirectory?.channel(for: approval.request.sessionID) == nil ? approval.request.conversationID : approval.request.sessionID
        }
        let requests = Set(approvals).union(!isOnline ? [] : Set(taskDirectory?.decisions.keys.map { $0 } ?? [])
            .union(taskDecisionOwners)
            .union([thread, shownOrigin].compactMap { $0?.waitingForUser == true ? $0?.id : nil })
            .union(secretRequests.map(\.sessionID))
            .union(takeoverAsks.map(\.sessionID)))
        return requests.filter { id in
            if id == root.id { return true }
            guard let owner = taskDirectory?.channel(for: id) else { return false }
            return root.appearance.primary || owner.id == root.id
        }.count
    }

    /// New content or an open decision in this channel, or a task in it that the owner marked unread.
    /// OpenCode reports every finished task to its channel, so the news is the reply there. Until then, or after
    /// the owner has read it, the task's own dot in the task list is enough. A background check that found nothing
    /// says nothing in the channel, so it doesn't light it either.
    func hasUnreadWork(in channel: OCSession) -> Bool {
        guard isOnline, channel.archivedAt == nil else { return false }
        if isUnread(channel) { return true }
        return taskDirectory?.tasks.contains { $0.channel.id == channel.id && $0.session.isMarkedUnread && $0.status != .working } == true
    }

    /// Whether the owner can mark this sidebar row as read.
    func canMarkChannelRead(_ item: OCSession, main: Bool) -> Bool {
        main ? (isNew(item) || hasUnreadWork(in: item)) && !active.contains(item.id) : hasUnreadWork(in: item)
    }

    /// Reading the chat does not dismiss an unanswered decision or a manual mark.
    private func isUnread(_ session: OCSession) -> Bool {
        session.isMarkedUnread || hasOpenRootDecision(session)
            || session.id != activeID && session.id != shownOrigin?.id && isNew(session)
    }

    func canAnswerTaskDecision(_ decision: OCTaskDecision) -> Bool {
        isOnline && verifiedTaskDecisionOwners.contains(decision.sessionID)
            && (decision.kind != .permission || !isSettled(decision.sessionID, decision.requestID))
            && waitingTasks.contains { $0.task.id == decision.sessionID && $0.decisions.contains(decision) }
    }

    func answerableTaskDecisions(under session: OCSession) -> [(task: OCTaskRecord, decision: OCTaskDecision)] {
        guard session.archivedAt == nil else { return [] }
        var result: [(task: OCTaskRecord, decision: OCTaskDecision)] = []
        if isOnline {
            result = waitingTasks.filter { $0.parents.contains(session.id) }
                .flatMap { row in row.decisions.map { (row.task, $0) } }
                .filter { canAnswerTaskDecision($0.decision) }
        }
        for waiting in earlyTaskDecisions.sorted(by: { $0.key < $1.key }).map(\.value) where waiting.parents.contains(session.id) {
            for decision in waiting.decisions where !result.contains(where: { $0.decision.id == decision.id }) {
                result.append((waiting.task, decision))
            }
        }
        return result.filter { $0.decision.kind != .permission || !isSettled($0.decision.sessionID, $0.decision.requestID) }
    }

    func forgetEarlyTaskDecisions(where remove: (OCWaitingTask) -> Bool) {
        let removed = earlyTaskDecisions.filter { remove($0.value) }.keys
        for id in removed { earlyTaskDecisions[id] = nil }
    }

    func cancelVisibleDecisionScan() {
        visibleDecisionScan?.cancel()
        visibleDecisionScan = nil
        visibleDecisionScanID = nil
        earlierDecisionScan?.cancel()
        earlierDecisionScan = nil
        visibleDecisionFolders.removeAll()
    }

    /// The displayed chat gets its own small decision pass before the server-wide task board.
    /// `again` starts a newer pass beside one that is still on its way. That one can be almost done.
    func refreshVisibleWorkerDecisions(again: Bool = false) {
        if again {
            earlierDecisionScan?.cancel()
            earlierDecisionScan = visibleDecisionScan
            visibleDecisionScan = nil
        }
        guard visibleDecisionScan == nil, let thread, let folder = thread.session.directory, !folder.isEmpty,
              thread.session.workspaceID == nil, thread.session.archivedAt == nil,
              !deactivated, !sceneInBackground else { return }
        let epoch = taskConnectionEpoch
        let scanID = UUID()
        visibleDecisionRound &+= 1
        let round = visibleDecisionRound
        visibleDecisionScanID = scanID
        visibleDecisionScan = Task(priority: .userInitiated) { [weak self, weak thread] in
            guard let self else { return }
            defer {
                if visibleDecisionScanID == scanID {
                    visibleDecisionScan = nil
                    visibleDecisionScanID = nil
                }
            }
            guard let thread else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && !sceneInBackground && !deactivated && taskConnectionEpoch == epoch &&
                    self.thread === thread && thread.session.directory == folder && thread.session.archivedAt == nil
            }
            let children = thread.refreshChildren()
            var loaded: Set<String>?
            var done = Set<String>()
            if let known = taskLocationScope?.loadedLocal {
                loaded = known
            } else {
                async let fetched = try? api.loadedLocations()
                await readVisibleWorkerDecisions(in: folder, thread: thread, round: round, stillOpening: current)
                guard current(), let locations = await fetched else { return }
                loaded = locations.local
                done = [folder]
            }
            guard current(), let locations = loaded else { return }
            let knownLocations = taskDirectory?.decisionLocations(channelID: thread.id) ?? [:]
            @MainActor func childrenFolders() -> Set<String> {
                Set(thread.childSessions.lazy.filter { $0.archivedAt == nil }.compactMap(\.directory))
            }
            @MainActor func scan(_ candidates: Set<String>) async {
                // One slow folder doesn't hold up the others. Work under way is the likeliest to ask for something.
                let busy = Set((taskDirectory?.tasks ?? []).filter(\.isOpen).compactMap(\.session.directory))
                let folders = candidates.intersection(locations).subtracting(done)
                    .filter { taskLocationScope?.closed.contains($0) != true }
                let waiting = folders.intersection(busy).sorted() + folders.subtracting(busy).sorted()
                done.formUnion(folders)
                await withTaskGroup(of: Void.self) { group in
                    for (index, directory) in waiting.enumerated() {
                        if index >= 5 { _ = await group.next() }
                        guard current() else { return }
                        group.addTask { await self.readVisibleWorkerDecisions(in: directory, thread: thread, round: round, stillOpening: current) }
                    }
                }
            }
            await scan(childrenFolders().union(knownLocations.keys).union([folder]))
            await children?.value
            if current() { await scan(childrenFolders()) }
        }
    }

    private func readVisibleWorkerDecisions(in folder: String, thread: OCThread, round: UInt64,
                                            stillOpening: @escaping @MainActor () -> Bool) async {
        let revision = decisionEventRevision
        let locationRevision = taskLocationRevision
        let api = api
        let endpoints: [(OCPushRequest.Kind, String)] = [(.permission, "/api/permission/request"), (.form, "/api/form")]
        // A newer pass can finish first. What it found counts.
        @MainActor func counts(_ kind: OCPushRequest.Kind) -> Bool {
            stillOpening() && visibleDecisionFolders[kind.rawValue + folder, default: 0] <= round
        }
        await withTaskGroup(of: (OCPushRequest.Kind, [OCValue]?).self) { group in
            for (kind, path) in endpoints {
                group.addTask {
                    guard let read = try? await api.inventory(path, query: OCAPI.location(folder)), read.complete,
                          read.data["location"]["directory"].string == folder,
                          read.data["location"]["workspaceID"] == .null,
                          case let .array(rows) = read.data["data"] else { return (kind, nil) }
                    return (kind, rows)
                }
            }
            for await (kind, rows) in group {
                guard let rows else { continue }
                guard stillOpening(), taskLocationRevision == locationRevision else { return }
                guard counts(kind) else { continue }
                visibleDecisionFolders[kind.rawValue + folder] = round
                let listed = Set(rows.compactMap { $0["id"].string })
                // Also what an older pass found only after this one had asked.
                for (id, waiting) in earlyTaskDecisions
                    where waiting.task.session.directory == folder && !decisionEvent(for: waiting.task.id, since: revision)
                    && waiting.decisions.allSatisfy({ $0.kind.rawValue == kind.rawValue && !listed.contains($0.requestID) }) {
                    earlyTaskDecisions[id] = nil
                }
                for row in rows {
                    guard stillOpening(), taskLocationRevision == locationRevision else { return }
                    guard counts(kind) else { break }
                    guard let owner = row["sessionID"].string, owner != thread.id, owner != OCServiceQuestion.owner,
                          let id = row["id"].string else { continue }
                    let request = OCPushRequest(conversationID: thread.id, sessionID: owner, requestID: id, kind: kind)
                    if let known = knownWorker(owner, in: thread), known.session.directory == folder, known.session.workspaceID == nil,
                       !decisionEvent(for: owner, since: revision) {
                        showEarly(row, kind: kind, owner: known.session, parents: known.parents, in: thread)
                        continue
                    }
                    await showVerifiedDecision(request, rows: [row], in: thread, revision: revision, directory: folder) { counts(kind) }
                }
            }
        }
    }

    /// The way from a worker up to this chat, when this device already has it. OpenCode never changes a session's parent.
    private func knownWorker(_ id: String, in thread: OCThread) -> (session: OCSession, parents: Set<String>)? {
        guard let owner = knownRow(id) else { return nil }
        var parents = Set<String>()
        var row = owner
        while row.archivedAt == nil, let parent = row.parentID, parents.insert(parent).inserted {
            if parent == thread.id { return (owner, parents) }
            guard let next = knownRow(parent) else { return nil }
            row = next
        }
        return nil
    }

    @discardableResult
    private func showEarly(_ row: OCValue, kind: OCPushRequest.Kind, owner: OCSession, parents: Set<String>, in thread: OCThread) -> Bool {
        guard kind == .permission || OCFormData(raw: row).status == "pending",
              let decision = OCTaskDecision(sessionID: owner.id, kind: kind == .permission ? .permission : .form, raw: row),
              // A list from before the answer can arrive after it.
              kind != .permission || !isSettled(owner.id, decision.requestID) else { return false }
        let task = OCTaskRecord(session: owner, channel: thread.session, status: .needsYou, decision: decision)
        let waiting = OCWaitingTask(task: task, decisions: [decision], parents: parents)
        if earlyTaskDecisions[decision.id] != waiting { earlyTaskDecisions[decision.id] = waiting }
        return true
    }

    /// False when a read failed or something changed on the way, so the request can still wait without showing.
    @discardableResult
    func showVerifiedDecision(_ request: OCPushRequest, rows: [OCValue], in thread: OCThread,
                              revision: UInt64, directory: String? = nil, stillOpening: @MainActor () -> Bool) async -> Bool {
        let epoch = taskConnectionEpoch
        let locationRevision = taskLocationRevision
        func changed(_ id: String) -> Bool {
            directory == nil ? decisionChanged(for: id, since: revision) : decisionEvent(for: id, since: revision)
        }
        func current() -> Bool {
            !deactivated && !Task.isCancelled && !sceneInBackground && isOpen(thread.id) &&
                taskConnectionEpoch == epoch && taskLocationRevision == locationRevision &&
                !changed(request.sessionID) && stillOpening()
        }
        guard request.conversationID == thread.id, thread.session.archivedAt == nil else { return true }
        guard current() else { return false }
        if request.sessionID == thread.id {
            thread.applyNotificationDecisionList(rows, kind: request.kind)
            return true
        }
        guard request.isPending(in: rows) else {
            forgetEarlyTaskDecisions { waiting in
                waiting.task.id == request.sessionID && waiting.decisions.contains {
                    $0.requestID == request.requestID && $0.kind.rawValue == request.kind.rawValue
                }
            }
            return true
        }
        guard let owner = try? await client.session(request.sessionID), current() else { return false }
        guard directory.map({ $0 == owner.directory && owner.workspaceID == nil }) ?? true else { return true }
        // Both the notification and folder inventory name an owner, not a
        // parent chain. Verify only that worker and its ancestors.
        var parents = Set<String>()
        var row = owner
        while row.archivedAt == nil, let parent = row.parentID, parents.insert(parent).inserted {
            if parent == thread.id {
                // The original request can settle while its ancestry is being read, even before the stream starts.
                let started = ContinuousClock.now
                guard let confirmed = try? await client.pendingDecisions(owner.id, kind: request.kind),
                      current(), !parents.contains(where: changed),
                      nativeDecisionChecks[owner.id].map({ $0 <= started }) != false else { return false }
                guard let raw = confirmed.first(where: {
                    $0["sessionID"].string == owner.id && $0["id"].string == request.requestID
                }) else { return true }
                showEarly(raw, kind: request.kind, owner: owner, parents: parents, in: thread)
                return true
            }
            guard let next = try? await client.session(parent), current() else { return false }
            row = next
        }
        return true
    }

    struct BoardRead {
        struct Key: Equatable {
            let epoch: UInt64
            let revision: UInt64
            let locationRevision: UInt64
            let session: String?
            let counts: Bool
        }

        let id = UUID()
        let key: Key
        let task: Task<OCHomeWidgetEvidence.Counts?, Never>
    }

    private func boardKey(counts: Bool) -> BoardRead.Key {
        .init(epoch: taskConnectionEpoch, revision: taskRevision, locationRevision: taskLocationRevision,
              session: activeID, counts: counts)
    }

    func refreshBoard() async {
        #if os(iOS)
        guard OCCompanionFeatures.included else {
            _ = await refreshBoard(countsAt: nil)
            return
        }
        let widgets = OCHomeWidgets.shared
        let revision = widgets.revision
        let shareCounts = widgets.acceptsCounts(profile: profile, revision: revision)
        let key = boardKey(counts: shareCounts)
        let counts = await refreshBoard(countsAt: shareCounts ? .now : nil) { [profile] in
            widgets.acceptsCounts(profile: profile, revision: revision)
        }
        guard let counts, shareCounts, !Task.isCancelled, isOnline, !sceneInBackground, key == boardKey(counts: true) else { return }
        if taskIssue != nil {
            widgets.clearCounts(profile: profile, revision: revision)
        } else {
            let project = widgets.favoriteID(in: profile).flatMap { id in
                taskDirectory?.channels.first { $0.id == id && OCHomeWidgets.mayOpen($0) }.map(OCHomeWidgets.label)
            }
            widgets.publish(profile: profile, revision: revision, project: project, needs: counts.needs, activity: counts.activity)
        }
        #else
        _ = await refreshBoard(countsAt: nil)
        #endif
    }

    /// Gates overlapping callers before the first native read, not after widget publication.
    func refreshBoard(countsAt: Date?,
                      canCount: @escaping @MainActor @Sendable () -> Bool = { true }) async -> OCHomeWidgetEvidence.Counts? {
        while !Task.isCancelled, isOnline, !sceneInBackground {
            let key = boardKey(counts: countsAt != nil && canCount())
            if let read = boardRead {
                if read.key == key, !read.task.isCancelled { return await read.task.value }
                _ = await read.task.value
                finishBoardRead(read)
                continue
            }
            let task = Task { await readBoard(key, countsAt: key.counts ? countsAt : nil, canCount: canCount) }
            let read = BoardRead(key: key, task: task)
            boardRead = read
            let counts = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            finishBoardRead(read)
            return counts
        }
        return nil
    }

    private func finishBoardRead(_ read: BoardRead) {
        guard boardRead?.id == read.id else { return }
        boardRead = nil
        resolvedTaskDecisions.removeAll()
    }

    private func readBoard(_ key: BoardRead.Key, countsAt: Date?,
                           canCount: @escaping @MainActor @Sendable () -> Bool) async -> OCHomeWidgetEvidence.Counts? {
        let (epoch, revision, locationRevision) = (key.epoch, key.revision, key.locationRevision)
        guard !Task.isCancelled, isOnline, !sceneInBackground, taskConnectionEpoch == epoch,
              taskLocationRevision == locationRevision else { return nil }
        let observedHints = requestOwners
        let earlyBeforeInventory = earlyTaskDecisions
        let scannedBefore = scannedTaskDecisionOwners
        let inventory = taskInventory
        let check = decisionCheck
        do {
            async let sessions = inventory.read(client, epoch: epoch, verifiesTotals: countsAt != nil)
            async let running = client.activeInventory()
            async let listed = readJobs()
            async let locations = OCTaskLocationScope.read(api)
            let (sessionSnapshot, activity) = try await (sessions, running)
            let (background, snapshot) = await (listed, locations)
            try Task.checkCancellation()
            // A pre-shutdown inventory arriving late must not make the location readable again.
            guard isOnline, taskConnectionEpoch == epoch, taskLocationRevision == locationRevision else { return nil }
            taskInventory.accept(sessionSnapshot, epoch: epoch)
            if sessionSnapshot.reconciled, sessionSnapshot.verified, taskDirectoryEpoch == epoch { reconcileOpenChildren() }
            if sessionSnapshot.complete { OCConversationCopy.keepOnly(Set(sessionSnapshot.rows.map(\.id)), profile: profile) }
            retryTasks()
            let rows = sessionSnapshot.rows.map { confirmedView(for: $0) }
            let base = await OCTaskDirectory.prepare(rows)
            guard !Task.isCancelled, isOnline, taskConnectionEpoch == epoch,
                  taskLocationRevision == locationRevision else { return nil }
            let scope = snapshot.loaded == nil ? snapshot.excluding(taskLocationScope?.closed ?? []) : snapshot
            let live = Set(activity.rows.keys)
            if let background {
                let settled = OCTaskJob.settled(background.rows, sessions: rows, active: live)
                if taskJobs != settled.jobs { taskJobs = settled.jobs }
                if cutOffTasks != settled.cutOff { cutOffTasks = settled.cutOff }
            }
            let jobs = taskJobs
            func work(running: Set<String>) -> [String: OCTaskWork] {
                Dictionary(rows.map { ($0.id, taskWork($0, running: running)) }) { first, _ in first }
            }
            let readable = rows.filter { scope.mayRead($0.directory) }
            // Each read costs ten messages, and a task that simply goes on changes its row all the time.
            let everySteps = sessionSnapshot.complete || taskStepsDue.map { $0 <= .now } != false
            if everySteps { taskStepsDue = .now + .seconds(15) }
            let before = Set((taskDirectory?.tasks ?? []).filter { $0.status == .working }.map(\.id))
            var wanted = OCTaskStepsRead.wanted(readable, running: live.union(jobs.keys), known: taskSteps)
            if !sessionSnapshot.complete {
                // Every list that a running task wrote was announced, so only its dates are new. How it ended is read once.
                var steps = taskSteps
                wanted.removeAll {
                    // OpenCode can still call a task running just after it ended.
                    guard live.contains($0.id), announcedSteps.follows($0.id), $0.raw["revert"] == .null,
                          let known = steps[$0.id], known.key.revert == .null, known.key.idle == $0.idleAt else { return false }
                    steps[$0.id]?.key = .init($0)
                    return true
                }
                if taskSteps != steps { taskSteps = steps }
            }
            let unread = wanted.filter {
                everySteps || !live.contains($0.id) || sessionSnapshot.named[$0.id] != nil || taskSteps[$0.id] == nil
            }
            if taskLocationScope != scope { taskLocationScope = scope }
            // A task that just ended keeps its state until its last steps are read.
            let settling = live.union(unread.filter { before.contains($0.id) }.map(\.id))
            guard let index = await projectBoard(base, active: settling, decisions: taskDirectory?.decisions ?? [:],
                                                 work: { work(running: settling) },
                                                 unavailable: taskDirectory?.decisionsUnavailable == true, key: key) else { return nil }
            let ids = base.ids
            let prior = index.decisions
            let waitingIndex = taskDirectoryWithWaits(index)
            if taskDirectory != waitingIndex { taskDirectory = waitingIndex }
            updatePlanWaitFolders(index, scope: scope)
            let provisionalRevision = taskPresentationRevision
            if taskDirectoryEpoch != epoch { taskDirectoryEpoch = epoch }
            if taskDirectoryRevision != revision { taskDirectoryRevision = revision }
            if taskIssue != nil { taskIssue = nil }
            let scanned = scannedTaskDecisionOwners
            let open = Set([activeID, selectedChannelID, shownOrigin?.id].compactMap { $0 })
            // OpenCode announces every request. A running conversation that was checked on this connection has none until then.
            let unchecked = live.filter {
                sessionSnapshot.complete || sessionSnapshot.named[$0] != nil || checkedDecisionOwners[$0] != check
                    || !verifiedTaskDecisionOwners.contains($0)
            }
            let earlyBeforeDecisions = earlyTaskDecisions
            let earlyOwnersBefore = Set(earlyBeforeDecisions.values.map(\.task.id))
            let noLongerListed = sessionSnapshot.complete && sessionSnapshot.verified
                ? Set(earlyBeforeInventory.values.map(\.task.id)).subtracting(ids) : []
            func handOffEarly(_ owners: Set<String>, observed: [String: OCWaitingTask]) {
                for (id, receipt) in observed where owners.contains(receipt.task.id) && earlyTaskDecisions[id] == receipt {
                    earlyTaskDecisions[id] = nil
                }
            }
            let candidates = Set(unchecked).union(prior.keys).union(taskDecisionOwners).union(earlyOwnersBefore)
                .union(pendingDecisionRechecks).union(scanned.keys).union(open).intersection(ids)
            // A cached request from an evicted folder must not reopen it. Keep
            // reading the conversations the owner is actually looking at.
            let decisionIDs = candidates.intersection(Set(readable.map(\.id)).union(open))
            let closed = candidates.subtracting(decisionIDs)
            let searched = taskSteps
            let stream = announcedSteps.reading(unread.map(\.id))
            async let readSteps = OCTaskStepsRead.read(client, sessions: unread, known: searched) { [weak self] directory in
                self?.canReadTaskPreview(in: directory) == true
            }
            let sessionLocations = base.sessions
            let plan = countsAt != nil && canCount() && sessionSnapshot.verified
                ? OCHomeWidgetEvidence.RequestPlan(board: index, scope: scope) : nil
            let boardFolders = plan?.folders.filter { !$0.value.isDisjoint(with: decisionIDs) } ?? [:]
            let decisionReadRevision = decisionEventRevision
            let canReadFolder: @MainActor @Sendable (String) -> Bool = { [weak self] path in
                guard let self, canCount(), taskLocationScope?.loadedLocal?.contains(path) == true else { return false }
                return canReadDecisionLocation(path, since: locationRevision, epoch: epoch)
            }
            var requests = OCHomeWidgetEvidence.Requests(complete: plan?.coversBoard == true)
            var locationMatches = true
            if let plan, !boardFolders.isEmpty {
                requests = await OCHomeWidgetEvidence.readRequests(in: boardFolders, api: api, canRead: canReadFolder)
                locationMatches = await plan.stillLoaded(api)
                if !locationMatches { requests = .init() }
            }
            let evidenceRevision = decisionEventRevision
            var folderResults: [String: [OCTaskDecision]] = [:]
            if plan == nil {
                for id in decisionIDs {
                    guard let row = sessionLocations[id], row.workspaceID == nil, let folder = row.directory,
                          let receipt = folderDecisionReads[folder], receipt.revision == evidenceRevision,
                          receipt.owners.contains(id),
                          nativeDecisionChecks[id].map({ $0 <= receipt.started }) != false,
                          canReadDecisionLocation(folder, since: locationRevision, epoch: epoch) else { continue }
                    folderResults[id] = receipt.decisions[id] ?? []
                }
                // These replies are a handoff, not a cache of pending requests.
                folderDecisionReads.removeAll()
            }
            let shared = decisionIDs.intersection(requests.verified)
            let canReadDecision: @MainActor @Sendable (String) -> Bool = { [weak self] id in
                guard let self, isOnline, taskConnectionEpoch == epoch else { return false }
                if [activeID, selectedChannelID, shownOrigin?.id].contains(id) { return true }
                return canReadDecisionLocation(sessionLocations[id]?.directory, since: locationRevision, epoch: epoch)
            }
            var result = try await OCTaskDirectory.readDecisions(
                client, sessionIDs: decisionIDs.subtracting(shared).subtracting(folderResults.keys), prior: prior, canRead: canReadDecision
            )
            // A scan that began before these authoritative reads settled may
            // finish later with an older answer. Never hand that answer back.
            guard !Task.isCancelled, taskConnectionEpoch == epoch else { return nil }
            let nativeReadEnded = ContinuousClock.now
            for id in result.verified.union(shared) { nativeDecisionChecks[id] = nativeReadEnded }
            result.verified.formUnion(folderResults.keys)
            for (id, items) in folderResults where !items.isEmpty { result.decisions[id] = items }
            result.verified.formUnion(shared)
            for id in shared { result.decisions[id] = requests.decisions[id] }

            // Messages only describe what a worker was doing; they cannot
            // make its pending decisions any more (or less) authoritative.
            let verifiedNow = result.verified.filter {
                !decisionChanged(for: $0, since: decisionReadRevision)
                    && canReadDecisionLocation(sessionLocations[$0]?.directory, since: locationRevision, epoch: epoch)
            }
            var earlyDecisions = prior
            for id in verifiedNow { earlyDecisions[id] = result.decisions[id] }
            let earlyOwners = verifiedTaskDecisionOwners.subtracting(candidates).union(verifiedNow)
            if earlyDecisions != prior || earlyOwners != verifiedTaskDecisionOwners {
                let projectedAt = decisionEventRevision
                let early = earlyDecisions == prior ? index : await projectBoard(
                    base, active: settling, decisions: earlyDecisions, work: { work(running: settling) },
                    unavailable: index.decisionsUnavailable, key: key
                )
                if let early, !Task.isCancelled, isOnline, taskConnectionEpoch == epoch, taskLocationRevision == locationRevision,
                   decisionEventRevision == projectedAt {
                    let waiting = taskDirectoryWithWaits(early)
                    if taskDirectory != waiting { taskDirectory = waiting }
                    if verifiedTaskDecisionOwners != earlyOwners { verifiedTaskDecisionOwners = earlyOwners }
                    handOffEarly(verifiedNow, observed: earlyBeforeDecisions)
                }
            } else {
                handOffEarly(verifiedNow, observed: earlyBeforeDecisions)
            }
            var steps = await readSteps
            try Task.checkCancellation()
            guard isOnline, taskConnectionEpoch == epoch else { return nil }
            for (id, read) in steps {
                if let observed = read.observedModel { taskModels.observe(observed, for: id) }
            }
            for id in announcedSteps.rewound { steps[id] = nil }
            for (id, list) in announcedSteps.lists where steps[id]?.key.revert == .null {
                // It was written while the messages were read.
                steps[id]?.steps = list
                steps[id]?.seen = nil
            }
            announcedSteps.read(steps.keys, during: stream)
            var known = taskSteps.filter { ids.contains($0.key) }
            known.merge(steps) { _, new in new }
            if taskSteps != known { taskSteps = known }
            let current: OCTaskDirectory
            let verifiedReplies: Set<String>
            let nowClosed: Set<String>
            let changedDuringRead: Set<String>
            while true {
                // A shutdown invalidates only that folder, not the sibling
                // evidence that returned while it was closing.
                let beforeProjection = taskLocationRevision
                let beforeDecisionProjection = decisionEventRevision
                let invalidated = decisionIDs.filter {
                    !canReadDecisionLocation(sessionLocations[$0]?.directory, since: locationRevision, epoch: epoch)
                }
                let changed = decisionIDs.filter { decisionChanged(for: $0, since: decisionReadRevision) }
                let untrusted = invalidated.union(changed)
                let verified = result.verified.subtracting(untrusted)
                var decisions = result.decisions.filter { !invalidated.contains($0.key) }
                // A concurrent reply says nothing about the owner's other
                // requests. Keep them visible, but require a fresh native
                // read before this owner gets answer controls again.
                for id in changed where !invalidated.contains(id) {
                    let returned = decisions[id] ?? []
                    let seen = Set(returned.map(\.id))
                    decisions[id] = returned + (prior[id] ?? []).filter { !seen.contains($0.id) }
                }
                if !resolvedTaskDecisions.isEmpty {
                    decisions = decisions.compactMapValues { rows in
                        let remaining = rows.filter { !wasResolved($0) }
                        return remaining.isEmpty ? nil : remaining
                    }
                }
                let unavailable = verified != decisionIDs.subtracting(invalidated)
                let projection: OCTaskDirectory
                if settling == live, prior == decisions, unavailable == index.decisionsUnavailable,
                   provisionalRevision == taskPresentationRevision {
                    projection = index
                } else {
                    guard let projected = await projectBoard(base, active: live, decisions: decisions, work: { work(running: live) },
                                                             unavailable: unavailable, key: key) else { return nil }
                    projection = projected
                }
                if beforeProjection != taskLocationRevision || beforeDecisionProjection != decisionEventRevision { continue }
                verifiedReplies = verified
                nowClosed = closed.union(invalidated)
                changedDuringRead = changed.subtracting(invalidated)
                current = projection
                reconcileTaskDecisionHints(observedHints, valid: ids, verified: verified.union(nowClosed), decisions: decisions)
                break
            }
            for (id, receipt) in scanned where scannedTaskDecisionOwners[id] == receipt {
                // Don't clear a newer discovery that landed while this snapshot was in flight.
                if verifiedReplies.contains(id) || (!ids.contains(id) || nowClosed.contains(id)) && scannedBefore[id] == receipt {
                    scannedTaskDecisionOwners[id] = nil
                }
            }
            let waitingCurrent = taskDirectoryWithWaits(current)
            if taskDirectory != waitingCurrent { taskDirectory = waitingCurrent }
            pendingDecisionRechecks = pendingDecisionRechecks.intersection(ids)
                .subtracting(verifiedReplies.union(nowClosed)).union(changedDuringRead)
            // Cached requests from a failed read stay visible without answer controls.
            let verified = verifiedTaskDecisionOwners.subtracting(candidates).union(verifiedReplies)
            if verifiedTaskDecisionOwners != verified { verifiedTaskDecisionOwners = verified }
            handOffEarly(verifiedReplies.union(nowClosed), observed: earlyBeforeDecisions)
            handOffEarly(noLongerListed, observed: earlyBeforeInventory)
            checkedDecisionOwners = checkedDecisionOwners.filter { ids.contains($0.key) }
            nativeDecisionChecks = nativeDecisionChecks.filter { ids.contains($0.key) }
            for id in verifiedReplies { checkedDecisionOwners[id] = check }
            recheckDecisions(missing: current.decisionsUnavailable, epoch: epoch)
            // Give cards published during a board read their own authoritative check.
            if !changedDuringRead.isEmpty || earlyTaskDecisions.contains(where: { earlyBeforeDecisions[$0.key] != $0.value }) {
                reloadTasks()
            }
            // Only folders that could answer a board request were needed for the handoff above.
            // Finish the census in this same coalesced refresh, without probing those folders again.
            let countsAreCurrent: @MainActor @Sendable () -> Bool = { [self] in
                !Task.isCancelled && isOnline && !sceneInBackground && canCount() && key == boardKey(counts: true)
                    && decisionEventRevision == decisionReadRevision
            }
            guard let countsAt, countsAreCurrent() else { return nil }
            if let plan, locationMatches {
                let widgetFolders = plan.folders.filter { boardFolders[$0.key] == nil }
                if !widgetFolders.isEmpty {
                    let remainder = await OCHomeWidgetEvidence.readRequests(in: widgetFolders, api: api) { path in
                        countsAreCurrent() && canReadFolder(path)
                    }
                    requests.decisions.merge(remainder.decisions, uniquingKeysWith: +)
                    requests.complete = requests.complete && remainder.complete
                }
                guard countsAreCurrent() else { return nil }
                // Recheck after the last batch. If there were no batches, still prove the empty scope.
                if boardFolders.isEmpty || !widgetFolders.isEmpty {
                    if !(await plan.stillLoaded(api)) { requests = .init() }
                }
                requests.complete = requests.complete && plan.coversBoard
            }
            guard countsAreCurrent() else { return nil }
            return OCHomeWidgetEvidence.counts(sessions: sessionSnapshot, board: index, active: activity.complete ? live : nil,
                                             jobs: background?.complete == true ? background?.rows : nil, requests: requests, at: countsAt)
        } catch {
            guard !Task.isCancelled, taskConnectionEpoch == epoch else { return nil }
            taskIssue = OCServerSelection.explain(error)
            taskInventory.missed()
            retryTasks()
            return countsAt == nil ? nil : .init()
        }
    }

    private func projectBoard(_ base: OCTaskDirectory.Base, active: Set<String>, decisions: [String: [OCTaskDecision]],
                              work: () -> [String: OCTaskWork], unavailable: Bool, key: BoardRead.Key) async -> OCTaskDirectory? {
        while !Task.isCancelled, isOnline, taskConnectionEpoch == key.epoch {
            let revision = taskPresentationRevision
            let directory = await base.project(active: active, decisions: decisions, work: work(),
                                               decisionsUnavailable: unavailable, reusing: taskDirectory, views: taskViewWatermarks)
            guard !Task.isCancelled, isOnline, taskConnectionEpoch == key.epoch else { return nil }
            // An acknowledgement or step event can arrive during the sort.
            // Reproject before replacing what it just put on screen.
            if revision == taskPresentationRevision { return directory }
        }
        return nil
    }

    private func canReadDecisionLocation(_ directory: String?, since inventoryRevision: UInt64, epoch: UInt64) -> Bool {
        guard isOnline, taskConnectionEpoch == epoch else { return false }
        guard let directory else { return true }
        return (taskLocationShutdowns[directory] ?? 0) <= inventoryRevision
            && taskLocationScope?.closed.contains(directory) != true
    }

    /// A reply receipt is optional background work. Require a positive native snapshot, then use
    /// the same shutdown check as task decisions before each probe and before using the result.
    func replyTaskLocationGuard(in directory: String) async -> OCTaskLaunch.ReceiptReadGuard? {
        let revision = taskLocationRevision
        let epoch = taskConnectionEpoch
        guard isOnline, let loaded = try? await api.loadedLocationDirectories(), loaded.contains(directory) else { return nil }
        let readable: OCTaskLaunch.ReceiptReadGuard = { [weak self] in
            self?.canReadDecisionLocation(directory, since: revision, epoch: epoch) == true
        }
        return readable() ? readable : nil
    }

    func canReadTaskPreview(in directory: String?) -> Bool {
        isOnline && taskLocationScope?.mayPreview(directory) == true
    }

    /// A server without this list has no background work to show. A failed read keeps the last answer.
    private func readJobs() async -> (rows: [String: [OCTaskJob]], complete: Bool)? {
        do { return try await OCTaskJob.read(api) }
        catch let error as OCError where error.status == 404 { return ([:], false) }
        catch { return nil }
    }

    /// One failed read is asked again quietly. The board mentions it only when that keeps failing.
    private func recheckDecisions(missing: Bool, epoch: UInt64) {
        guard missing else {
            decisionRecheck?.cancel()
            decisionRecheck = nil
            if missesDecisions { missesDecisions = false }
            return
        }
        guard decisionRecheck == nil else { return }
        decisionRecheck = Task { [weak self] in
            for wait in [2, 6, 15] {
                guard (try? await Task.sleep(for: .seconds(wait))) != nil,
                      let self, taskConnectionEpoch == epoch else { return }
                reloadTasks()
            }
            guard (try? await Task.sleep(for: .seconds(5))) != nil, let self, taskConnectionEpoch == epoch else { return }
            missesDecisions = true
            decisionRecheck = nil
        }
    }

    var checkingRecentDecisions: Bool {
        recentDecisionsIncomplete == nil || !scannedTaskDecisionOwners.isEmpty
    }

    var incompleteDecisionDiscovery: Bool {
        recentDecisionsIncomplete == true || missesDecisions || taskIssue != nil
    }

    /// A question asked while the app was closed sends no event, and its task is
    /// idle, so the board can't know about it. Look once after connecting.
    func discoverRecentDecisions(epoch: UInt64, now: Date = .now) async {
        let since = now.addingTimeInterval(-14 * 24 * 60 * 60)
        for attempt in 0..<4 {
            // Let the Tasks panel finish its own scan instead of cancelling it.
            _ = await taskDecisionScan?.task.value
            let incomplete = await discoverBoardDecisions(channelID: nil, epoch: epoch, minimumRevision: 0, since: since)
            guard !Task.isCancelled, taskConnectionEpoch == epoch else { return }
            if incomplete != nil { return }
            try? await Task.sleep(for: .seconds(1 << attempt))
        }
        if !Task.isCancelled, taskConnectionEpoch == epoch {
            // Nothing was checked, so a later scan has to cover all of it.
            failedRecentDecisionLocations = Set((taskDirectory?.decisionLocations(channelID: nil, since: since) ?? [:]).keys)
            recentDecisionsIncomplete = true
        }
    }

    @discardableResult
    func discoverBoardDecisions(channelID: String?, epoch: UInt64, minimumRevision: UInt64, since: Date? = nil,
                                retries: [Duration] = [.seconds(2), .seconds(6), .seconds(15)]) async -> Bool? {
        guard !Task.isCancelled, isOnline, taskDirectoryEpoch == epoch, taskConnectionEpoch == epoch,
              taskDirectoryRevision >= minimumRevision, let taskDirectory else { return nil }
        let locations = taskDirectory.decisionLocations(channelID: channelID, since: since)
        let preceding = taskDecisionScan?.task
        preceding?.cancel()
        let id = UUID()
        let scan = Task<Bool?, Never> {
            // A scope change cancels and drains outstanding requests before starting another scan.
            _ = await preceding?.value
            guard !Task.isCancelled, isOnline, taskConnectionEpoch == epoch else { return nil }
            let evidenceRevision = decisionEventRevision
            let started = ContinuousClock.now
            let failed = await OCTaskDirectory.scanDecisionLocations(
                api, locations: locations, retries: retries, inventoryRevision: { [self] in taskLocationRevision },
                canRead: { [self] folder, revision in canReadDecisionLocation(folder, since: revision, epoch: epoch) }
            ) { [self] folder, revision, allowed, result in
                // No await between the shutdown check and handing the hints to the board.
                guard !Task.isCancelled, canReadDecisionLocation(folder, since: revision, epoch: epoch) else { return }
                if !result.owners.isEmpty, let verified = result.verified, decisionEventRevision == evidenceRevision {
                    folderDecisionReads[folder] = .init(revision: evidenceRevision, started: started, owners: allowed, decisions: verified)
                }
                for owner in result.owners { scannedTaskDecisionOwners[owner] = UUID() }
                if !result.owners.isEmpty { reloadTasks() }
            }
            guard !Task.isCancelled, isOnline, taskConnectionEpoch == epoch else { return nil }
            if since != nil {
                failedRecentDecisionLocations = failed
                recentDecisionsIncomplete = !failed.isEmpty
            } else if channelID == nil, failed.isEmpty, recentDecisionsIncomplete == true,
                      failedRecentDecisionLocations.isSubset(of: locations.keys) {
                failedRecentDecisionLocations.removeAll()
                recentDecisionsIncomplete = false
            }
            return !failed.isEmpty
        }
        taskDecisionScan = (id, scan)
        let incomplete = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        if taskDecisionScan?.id == id { taskDecisionScan = nil }
        return incomplete
    }
}

struct OCWorkspaceTaskReader: ViewModifier {
    let workspace: OCWorkspace
    @Environment(\.scenePhase) private var phase

    static func canRead(phase: ScenePhase, online: Bool) -> Bool { phase == .active && online }

    private struct Refresh: Equatable {
        var session: String?
        var revision: UInt64
        var epoch: UInt64
    }

    func body(content: Content) -> some View {
        let signal = Refresh(session: workspace.activeID, revision: workspace.taskRevision, epoch: workspace.taskConnectionEpoch)
        let ready = Self.canRead(phase: phase, online: workspace.isOnline) && workspace.taskDirectoryEpoch == signal.epoch
        let schedules = OCProjectWork.ScheduleRead(workspace: workspace, enabled: ready)
        let plans = OCWorkspace.TaskWaitPlanRead(workspace: workspace)
        let deadline = workspace.taskWaitDeadline
        content.modifier(OCTaskRefresh(active: Self.canRead(phase: phase, online: workspace.isOnline), signal: signal) {
            await workspace.refreshBoard()
        })
        .modifier(OCTaskRefresh(active: schedules != nil, signal: schedules) {
            if let schedules { await workspace.readTaskSchedules(schedules) }
        })
        .modifier(OCTaskRefresh(active: ready, signal: plans) {
            await workspace.readTaskWaitPlans(plans)
        })
        .task(id: deadline) {
            guard let deadline else { return }
            do {
                while deadline.timeIntervalSinceNow > 0 {
                    try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                }
            }
            catch { return }
            guard !Task.isCancelled else { return }
            workspace.refreshTaskWaits()
        }
        .task(id: workspace.isOnline && workspace.taskDirectoryEpoch == signal.epoch ? signal.epoch : nil) {
            guard workspace.isOnline, workspace.taskDirectoryEpoch == signal.epoch else { return }
            await workspace.discoverRecentDecisions(epoch: signal.epoch)
        }
    }
}

enum OCReadPresentation {
    static func sidebarExposesChat(keepingTasksOpen: Bool, split: Bool) -> Bool {
        !keepingTasksOpen || split
    }

    /// Leaving the app is noted for the unread line, also under an open artifact. Earlier messages that are still
    /// coming in need their place kept, so those are laid out first.
    static func transcriptRests(visible: Bool, underArtifact: Bool, active: Bool, paging: Bool) -> Bool {
        (!visible || underArtifact) && active && !paging
    }

    static func transcriptExposed(visible: Bool, covered: Bool) -> Bool {
        visible && !covered
    }

    static func composerReachable(visible: Bool, underArtifact: Bool) -> Bool {
        visible && !underArtifact
    }
}

/// Only report the exact idle transition displayed at the end of the conversation.
/// OpenCode keeps the read state and rejects a stale observation of a newer reply.
struct OCViewedReply: ViewModifier {
    let workspace: OCWorkspace
    let thread: OCThread
    let visible: Bool
    @Environment(\.scenePhase) private var phase

    struct Observation: Equatable {
        let sessionID: String
        let idle: Int

        @MainActor init?(workspace: OCWorkspace, thread: OCThread) {
            let row = thread.session
            guard workspace.isOpen(row.id), workspace.isOnline, thread.connected,
                  thread.loaded, !thread.working, row.hasNewReply, let idle = row.raw["time"]["idle"].int else { return nil }
            self.sessionID = row.id
            self.idle = idle
        }
    }

    func body(content: Content) -> some View {
        let observation = visible && phase == .active ? Observation(workspace: workspace, thread: thread) : nil
        content.task(id: observation) {
            guard let observation else { return }
            // Without another try, one lost request would leave the dot on a reply that was read.
            for delay in [450, 3_000, 15_000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard observation == Observation(workspace: workspace, thread: thread) else { return }
                do {
                    _ = try await workspace.api.send("POST", "/api/session/" + OCAPI.segment(observation.sessionID) + "/view",
                                                     body: ["idle": .number(Decimal(observation.idle))])
                    return
                } catch {
                    // Keep the unread indication until the server confirms the read.
                }
            }
        }
    }
}

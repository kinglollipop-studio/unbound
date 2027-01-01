import Foundation
import Observation
import WatchKit

enum WatchPlace: Hashable { case chat(String), ask(String) }

/// Something that waits for the owner's answer.
struct WatchAsk: Identifiable, Equatable {
    enum Kind { case permission, question }

    let id: String
    let sessionID: String
    /// The folder the question waits in, needed for a global question.
    let directory: String
    /// The chat that asks, or the chat whose task asks.
    let chat: String
    let kind: Kind
    let raw: OCValue

    var title: String {
        switch kind {
        case .permission: OCPermissionAction(raw["action"].string ?? "").title + "?"
        case .question: question
        }
    }

    /// OpenCode calls every question from an agent "Questions", so the first one speaks for itself.
    private var question: String {
        let form = OCFormData(raw: raw)
        guard form.title.isEmpty || form.title == "Questions" else { return form.title }
        let first = form.fields.first { !$0.hidden }
        return [first?.description, first?.title].compactMap { $0 }.first { !$0.isEmpty } ?? "A question for you"
    }

    var resources: [String] { Self.words(raw["resources"]) }
    private var saved: [String] { Self.words(raw["save"]) }

    /// OpenCode saves nothing for a request without a save pattern, so the project's own settings keep it instead.
    var grant: OCPermissionGrant? {
        guard saved.isEmpty else { return nil }
        return OCPermissionGrant(sessionID: sessionID, requestID: id, action: raw["action"].string ?? "", resources: resources)
    }

    /// What Always allow would cover, in plain words.
    var alwaysCovers: String {
        let patterns = grant?.resources ?? saved
        let text = if patterns.contains("*") {
            "Always allow covers every request like this in this project, not only this one."
        } else if Set(patterns) == Set(resources) {
            "Always allow covers only what’s shown here, in this project."
        } else {
            "Always allow covers this in this project:\n" + patterns.joined(separator: "\n")
        }
        guard raw["metadata"]["required"].bool == true else { return text }
        return text + " A managed policy requires approval here, so OpenCode may ask again."
    }

    private static func words(_ value: OCValue) -> [String] {
        value.array.compactMap { $0.string?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

/// The result of an alert action shown in the Watch app.
struct WatchApprovalNotice: Identifiable, Equatable {
    var id = UUID()
    var outcome: OCApprovalOutcome?
    var target: OCApprovalTarget?
    /// The Watch's server doesn't have the request, so connecting again is offered here.
    var otherServer = false
}

/// Everything on the Watch comes from the server, so nothing here needs the iPhone once it is linked.
@MainActor @Observable
final class WatchModel {
    enum AskLookup: Equatable { case checking, failed(String), otherServer }
    private(set) var link: OCWatchLink?
    private(set) var api: OCAPI?
    private(set) var chats: [OCSession] = []
    private(set) var busy: Set<String> = []
    private(set) var asks: [WatchAsk] = []
    private var pendingChats: [OCSession] = []
    /// Why the last refresh failed. The chats already shown stay.
    private(set) var problem: String?
    private(set) var loaded = false
    private(set) var linking = false
    var path: [WatchPlace] = []
    var call: WatchCall? {
        didSet {
            // A request opened over a call stays open when the call ends.
            guard call == nil, let id = callPath.last else { return }
            callPath = []
            path = [.ask(id)]
        }
    }
    /// The request opened over the call, which covers everything on `path`.
    var callPath: [String] = []
    /// Whether an approval opened from an alert is still being looked up on the server.
    private(set) var askLookups: [String: AskLookup] = [:]
    /// Shown when an alert action answered a request or failed to.
    var approvalNotice: WatchApprovalNotice?
    @ObservationIgnored private var approvalTargets: [String: OCApprovalTarget] = [:]
    @ObservationIgnored private var approvalLookups: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// The last server identity the iPhone handed over WatchConnectivity.
    @ObservationIgnored private var phoneHandoff: OCWatchOriginHandoff?

    private var faceVoice = OCWatchVoiceLaunch()
    @ObservationIgnored private var faceVoiceChat: OCSession?
    private(set) var faceVoiceProblem: String?
    var faceVoiceDeadline: ContinuousClock.Instant? { faceVoice.deadline }

    @ObservationIgnored private var known: [String: OCSession] = [:]
    @ObservationIgnored private var refreshing: Task<Void, Never>?

    @ObservationIgnored private var shelf = OCWatchSnapshot()
    @ObservationIgnored private var cache: OCWatchCache?
    @ObservationIgnored private var lastRefresh: ContinuousClock.Instant?
    @ObservationIgnored private var lastList: ContinuousClock.Instant?
    /// The refresh in flight: which one it is, and whether it reads the chat list.
    @ObservationIgnored private var round = 0
    @ObservationIgnored private var listing = false
    @ObservationIgnored private var lookups: OCWatchLookups?
    @ObservationIgnored private var decisions = OCWatchDecisionBook()
    @ObservationIgnored private var activeSessions = Set<String>()
    @ObservationIgnored private var foreground: UUID?
    @ObservationIgnored private var followingDecisions: Task<Void, Never>?
    @ObservationIgnored private var settingsRead: Task<Void, Never>?
    @ObservationIgnored private var resolvingAsks = Set<String>()
    @ObservationIgnored private var checkingInterrupted = [String: Task<Void, Never>]()
    @ObservationIgnored private var interruptedDuringRead = Set<String>()
    @ObservationIgnored private var unverifiedApprovals = Set<String>()
    @ObservationIgnored private var approvalsAfterInterrupt: [String: Set<String>] = [:]
    @ObservationIgnored private var confirmAgain = Set<String>()
    @ObservationIgnored private var decisionReadAt: ContinuousClock.Instant?
    @ObservationIgnored private var folderReadAt: [String: ContinuousClock.Instant] = [:]
    private typealias DecisionReads = [String: Set<OCWatchDecisionBook.Kind>]

    init() {
        if let link = WatchKeychain.load(), let api = try? link.api() { install(link, api: api) }
    }

    private func install(_ link: OCWatchLink, api: OCAPI) {
        self.link = link
        self.api = api
        let cache = OCWatchCache(link: link)
        self.cache = cache
        shelf = cache.load() ?? OCWatchSnapshot()
        chats = shelf.sessions
        for chat in chats { known[chat.id] = chat }
    }

    var client: OCSessionClient? { api.map(OCSessionClient.init(api:)) }
    var everything: OCSession? { chats.first { $0.appearance.primary } ?? chats.first }
    var homeChats: [OCSession] {
        let primary = chats.prefix(chats.first?.appearance.primary == true ? 1 : 0)
        return Array(primary) + pendingChats + chats.dropFirst(primary.count)
    }

    func historyVisibility() -> WatchHistoryVisibility {
        WatchHistoryVisibility(deleteFolders: { [weak self] scope in
            self?.api?.scopeID == scope ? (self?.shelf.deleteFolders ?? []) : []
        }, rememberDelete: { [weak self] scope, directory in
            guard let self, api?.scopeID == scope, shelf.rememberDelete(in: directory) else { return }
            cache?.save(shelf)
        })
    }

    func savedLines(in session: OCSession, scope: UUID) -> [WatchLine] {
        api?.scopeID == scope ? shelf.lines(in: session) : []
    }

    func save(lines: [WatchLine], in session: OCSession, scope: UUID) {
        if api?.scopeID == scope, shelf.save(lines: lines, in: session) { cache?.save(shelf) }
    }

    func chat(_ id: String) -> OCSession? { chats.first { $0.id == id } ?? known[id] }

    func connect() async {
        guard !linking else { return }
        linking = true
        problem = nil
        defer { linking = false }
        do {
            let link = try await WatchPhone.shared.askForLink()
            let api = try link.api()
            _ = try await api.get("/api/info")
            try WatchKeychain.save(link)
            if self.api != nil { leaveServer() }
            install(link, api: api)
            await refresh(force: true)
            retryLookups()
        } catch { problem = Self.explain(error) }
    }

    /// The iPhone shares its paired origin over the existing WatchConnectivity connection.
    func startPhoneHandoff() {
        WatchPhone.shared.start { [weak self] handoff in
            self?.receivePhoneHandoff(handoff)
        }
    }

    private func receivePhoneHandoff(_ handoff: OCWatchOriginHandoff) {
        phoneHandoff = handoff
        // The address and sign-in are unchanged, so the connection and saved chats stay valid.
        guard let updated = link?.adopting(handoff), (try? WatchKeychain.save(updated)) != nil else { return }
        link = updated
    }

    /// Nothing from the last server may stay when the link changes, except the alerts still being looked for.
    private func leaveServer() {
        let visible = foreground != nil
        let (path, targets) = (callPath.isEmpty ? path : callPath.map { .ask($0) }, approvalTargets.filter { askLookups[$0.key] != nil })
        reset()
        self.path = path.filter { if case .ask(let id) = $0 { targets[id] != nil } else { false } }
        approvalTargets = targets
        askLookups = targets.mapValues { _ in .otherServer }
        setForeground(visible)
    }

    func disconnect() {
        WatchKeychain.remove()
        reset()
    }

    private func reset() {
        setForeground(false)
        cache?.clear()
        cache = nil
        lookups = nil
        shelf = OCWatchSnapshot()
        lastList = nil
        lastRefresh = nil
        decisions = OCWatchDecisionBook()
        activeSessions = []
        pendingChats = []
        unverifiedApprovals = []
        approvalsAfterInterrupt = [:]
        decisionReadAt = nil
        folderReadAt = [:]
        askLookups = [:]
        phoneHandoff = nil
        approvalTargets = [:]
        for lookup in approvalLookups.values { lookup.task.cancel() }
        approvalLookups = [:]
        approvalNotice = nil
        call?.end()
        faceVoice.cancel()
        faceVoiceChat = nil
        faceVoiceProblem = nil
        (link, api, problem) = (nil, nil, nil)
        (chats, busy, asks, known, path, loaded) = ([], [], [], [:], [], false)
    }

    /// The list and activity need only occasional reads; decisions have their own feed.
    func runForeground() async {
        guard !Task.isCancelled, let client else { return }
        setForeground(true)
        guard let visit = foreground, followingDecisions == nil else { return }
        let feed = Task { await followDecisions(client, visit: visit) }
        followingDecisions = feed
        defer { if foreground == visit { setForeground(false) } }
        while foreground == visit, !Task.isCancelled {
            await refresh(home: path.isEmpty)
            let delay = path.isEmpty ? (busy.isEmpty ? 28 : 12) : 5
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    func setForeground(_ visible: Bool) {
        if visible {
            if foreground == nil {
                foreground = UUID()
                // Returning to the wrist reads at once. Folders go on in turn, so short glances reach all of them.
                decisionReadAt = nil
            }
            if lookups == nil, foreground != nil, let client {
                lookups = OCWatchLookups { id in
                    await OCAPI.$readTimeout.withValue(3) { try? await client.session(id) }
                }
            }
        } else {
            foreground = nil
            decisionReadAt = nil
            followingDecisions?.cancel()
            followingDecisions = nil
            refreshing?.cancel()
            refreshing = nil
            settingsRead?.cancel()
            settingsRead = nil
            lastRefresh = nil
            round += 1
            if let lookups {
                lookups.invalidate()
                Task { await lookups.cancel() }
            }
            lookups = nil
            for task in checkingInterrupted.values { task.cancel() }
            checkingInterrupted = [:]
            resolvingAsks = []
            interruptedDuringRead = []
            confirmAgain = []
            decisions.endSnapshot()
        }
    }

    private func canRead(_ visit: UUID, _ api: OCAPI) -> Bool {
        foreground == visit && self.api?.scopeID == api.scopeID && !Task.isCancelled
    }

    private func followDecisions(_ client: OCSessionClient, visit: UUID) async {
        while canRead(visit, client.api) {
            do {
                let (bytes, response) = try await client.api.events(openingWithin: 2, types: OCWatchDecisionBook.eventTypes)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      http.mimeType == "text/event-stream", canRead(visit, client.api) else {
                    throw OCError("OpenCode’s decision stream is unavailable.")
                }

                // A heartbeat can precede subscription. Only server.connected is
                // proof that a new decision cannot fall between stream and snapshot.
                let opening = Task {
                    try await Task.sleep(for: .seconds(2))
                    bytes.task.cancel()
                }
                defer { opening.cancel() }
                try await withThrowingTaskGroup(of: Void.self) { group in
                    defer { group.cancelAll() }
                    var connected = false
                    for try await line in bytes.lines {
                        guard canRead(visit, client.api) else { return }
                        guard line.hasPrefix("data:") else { continue }
                        let event = try JSONDecoder().decode(OCValue.self, from: Data(line.dropFirst(5).utf8))
                        if event["type"] == "server.connected" {
                            guard !connected else { continue }
                            connected = true
                            opening.cancel()
                            decisions.beginSnapshot()
                            group.addTask { await self.recoverDecisions(client, visit: visit) }
                            continue
                        }
                        guard connected else { throw OCError("OpenCode has not confirmed the decision subscription.") }
                        if event["type"] == "session.execution.interrupted",
                           let owner = event["data"]["sessionID"].string {
                            decisions.interrupt(owner: owner)
                            if decisions.readingSnapshot { interruptedDuringRead.insert(owner) }
                            if decisions.readingSnapshot || !decisions.permissionIDs(for: owner).isEmpty {
                                unverifiedApprovals.insert(owner)
                                approvalsAfterInterrupt[owner] = nil
                                publishAsks()
                            }
                            confirmInterrupted(owner, client: client, visit: visit)
                            continue
                        }
                        guard decisions.accept(event) else { throw OCError("OpenCode could not confirm a decision update.") }
                        if event["type"] == "permission.asked",
                           let owner = event["data"]["sessionID"].string, unverifiedApprovals.contains(owner),
                           let id = event["data"]["id"].string {
                            // The interruption can't settle an approval that OpenCode asked for afterwards.
                            approvalsAfterInterrupt[owner, default: []].insert(id)
                        }
                        publishAsks()
                        resolveAskOwners(client, visit: visit)
                    }
                    throw OCError("OpenCode’s decision stream closed.")
                }
            } catch {
                guard canRead(visit, client.api) else { return }
                // Events are not replayed. Check the native lists even if the stream
                // is refused; retry after a short polling window, without a hot loop.
                let retry = ContinuousClock.now + .seconds(12)
                decisions.beginSnapshot()
                _ = await readDecisions(client, visit: visit, retrying: nil, fallback: true)
                try? await Task.sleep(until: retry)
            }
        }
    }

    private func recoverDecisions(_ client: OCSessionClient, visit: UUID) async {
        var nextAudit = ContinuousClock.now
        var retry: DecisionReads?
        while canRead(visit, client.api) {
            let now = ContinuousClock.now
            let audit = now >= nextAudit
            if audit { nextAudit = now + .seconds(35) }
            let missing = await readDecisions(client, visit: visit, retrying: audit ? nil : retry)
            let complete = missing?.isEmpty == true
            retry = complete ? nil : missing
            // A stopped OpenCode tool can drop a permission without a reply frame.
            // The sparse audit corrects that; ordinary decisions arrive on the stream.
            try? await Task.sleep(until: complete ? nextAudit : min(nextAudit, .now + .seconds(4)))
            guard canRead(visit, client.api) else { return }
            decisions.beginSnapshot()
        }
    }

    private func readDecisions(_ client: OCSessionClient, visit: UUID, retrying: DecisionReads?,
                               fallback: Bool = false) async -> DecisionReads? {
        let api = client.api
        defer {
            if foreground == visit {
                decisions.endSnapshot()
                let owners = interruptedDuringRead.union(unverifiedApprovals)
                interruptedDuringRead = []
                for owner in owners { confirmInterrupted(owner, client: client, visit: visit) }
            }
        }
        // Connect, disconnect and audit share one budget, even if the
        // connection keeps flapping before a full snapshot returns. A retry of
        // specific folders reads right away, and a fresh wrist visit starts clean.
        if retrying == nil, let due = decisionReadAt?.advanced(by: .seconds(12)) { try? await Task.sleep(until: due) }
        guard canRead(visit, api) else { return nil }
        decisionReadAt = .now
        var haveInventory = true
        let wanted: DecisionReads
        if let retrying {
            wanted = retrying
        } else {
            let loadedFolders = await OCAPI.$readTimeout.withValue(3) { try? await api.loadedLocationDirectories() }
            guard canRead(visit, api) else { return nil }
            let folders: Set<String>
            if let loadedFolders {
                folders = loadedFolders
                decisions.retain(folders: folders)
                folderReadAt = folderReadAt.filter { folders.contains($0.key) }
            } else {
                // With no folder inventory, read every folder we already know about,
                // including cached chats, so a cold start or slow debug endpoint still shows approvals.
                haveInventory = false
                folders = Set(activeSessions.compactMap { known[$0]?.directory })
                    .union(chats.compactMap(\.directory))
                    .union(known.values.compactMap(\.directory))
                    .union(decisions.rows.keys.filter { !$0.isEmpty })
            }
            wanted = Dictionary(uniqueKeysWithValues: folders.map { ($0, [.permission, .form]) })
        }
        let open = path.reversed().lazy.compactMap { if case .chat(let id) = $0 { id } else { nil } }.first
        let first = open.flatMap { chat($0)?.directory }
        let pending = Set(decisions.rows.filter { !($0.value.permissions ?? []).isEmpty || !($0.value.forms ?? []).isEmpty }.keys)
        // The open chat comes first; every other folder rotates by last read so
        // quiet or unknown folders are never starved by folders already waiting.
        let order = OCWatchReads.sweepOrder(Array(wanted.keys), open: first, pending: pending,
                                            readAt: folderReadAt, now: ContinuousClock.now)
        // On an established stream, take the complete starting inventory. Only
        // the repeatedly polled fallback and a failed inventory rotate through larger inventories.
        let ordered = (fallback || !haveInventory) ? Array(order.prefix(8)) : order
        let results = await OCWatchReads.bounded(ordered, limit: 2) { directory in
            let read = await OCAPI.$readTimeout.withValue(3) {
                await OCWatchDecisionRows.read(in: directory, api: api, kinds: wanted[directory] ?? [])
            }
            return (directory, read)
        } each: { directory, read in
            guard canRead(visit, api) else { return }
            // Also after a failed read, so one slow folder can't hold up the others.
            folderReadAt[directory] = .now
            decisions.merge(read, in: directory)
            publishAsks()
            resolveAskOwners(client, visit: visit)
        }
        guard canRead(visit, api) else { return nil }
        publishAsks()
        resolveAskOwners(client, visit: visit)
        // With no folder inventory, the recovery retry should not wait out the full budget.
        if !haveInventory { decisionReadAt = nil }
        guard haveInventory else { return nil }
        var missing = wanted
        for (directory, read) in results {
            let failed = read.missing(wanted[directory] ?? [])
            missing[directory] = failed.isEmpty ? nil : failed
        }
        return missing
    }

    private func confirmInterrupted(_ owner: String, client: OCSessionClient, visit: UUID) {
        guard canRead(visit, client.api) else { return }
        let ids = decisions.permissionIDs(for: owner).subtracting(approvalsAfterInterrupt[owner] ?? [])
        guard !ids.isEmpty else {
            if !interruptedDuringRead.contains(owner) { clearInterrupted(owner) }
            return
        }
        guard checkingInterrupted[owner] == nil else { confirmAgain.insert(owner); return }
        checkingInterrupted[owner] = Task {
            defer {
                if foreground == visit {
                    checkingInterrupted[owner] = nil
                    if confirmAgain.remove(owner) != nil { confirmInterrupted(owner, client: client, visit: visit) }
                }
            }
            var pause = 1
            while canRead(visit, client.api) {
                let waiting = decisions.permissionIDs(for: owner).subtracting(approvalsAfterInterrupt[owner] ?? [])
                guard !waiting.isEmpty else {
                    if !interruptedDuringRead.contains(owner) { clearInterrupted(owner) }
                    return
                }
                let live = await OCAPI.$readTimeout.withValue(3) {
                    try? await client.api.inventory("/api/session/\(OCAPI.segment(owner))/permission")
                }
                guard canRead(visit, client.api), !Task.isCancelled else { return }
                if let live, live.complete, case let .array(rows) = live.data["data"] {
                    for id in waiting.subtracting(Set(rows.compactMap { $0["id"].string })) {
                        decisions.close(.permission, id: id, owner: owner)
                    }
                    if !interruptedDuringRead.contains(owner), confirmAgain.contains(owner) == false {
                        clearInterrupted(owner)
                    }
                    publishAsks()
                    return
                }
                // A failed check must not leave approvals hidden until the next audit.
                try? await Task.sleep(for: .seconds(pause))
                pause = min(15, pause * 2)
            }
        }
    }

    private func clearInterrupted(_ owner: String) {
        unverifiedApprovals.remove(owner)
        approvalsAfterInterrupt[owner] = nil
    }

    private func resolveAskOwners(_ client: OCSessionClient, visit: UUID) {
        let owners = unresolvedAskOwners().subtracting(resolvingAsks)
        guard !owners.isEmpty else { return }
        resolvingAsks.formUnion(owners)
        Task {
            defer { if foreground == visit { resolvingAsks.subtract(owners) } }
            var pause = 1
            while canRead(visit, client.api) {
                let missing = unresolvedAskOwners().intersection(owners)
                guard !missing.isEmpty, canRead(visit, client.api),
                      await adopt(missing, client: client), canRead(visit, client.api) else { return }
                publishAsks()
                if unresolvedAskOwners().isDisjoint(with: owners) { return }
                try? await Task.sleep(for: .seconds(pause))
                pause = min(20, 2 * pause)
            }
        }
    }

    private func unresolvedAskOwners() -> Set<String> {
        Set(asks.lazy.map(\.sessionID).filter { id in
            id != "global" && (self.known[id] == nil || self.root(of: id)?.parentID != nil)
        })
    }

    /// Home and an open chat share inventory, but neither waits for it to show its messages.
    func refresh(home: Bool = true, force: Bool = false) async {
        guard let visit = foreground, let client, canRead(visit, client.api) else { return }
        let asked = round
        while let running = refreshing {
            // Home needs the list. Try again needs a list read that began after the tap.
            let enough = force ? round > asked && listing : !home || listing
            await running.value
            if refreshing == running { refreshing = nil }
            if enough || !canRead(visit, client.api) { return }
        }
        let now = ContinuousClock.now
        let showList = force || !loaded || lastList.map({ now - $0 >= .seconds(home ? 30 : 60) }) != false
        guard force || home && showList || lastRefresh.map({ now - $0 >= .seconds(4) }) != false else { return }
        lastRefresh = now
        round += 1
        listing = showList
        if showList { settingsRead = OCVoiceSettingsStore.shared.refresh(api: client.api) }
        let task = Task { await read(client: client, showList: showList, visit: visit) }
        refreshing = task
        await task.value
        if refreshing == task { refreshing = nil }
    }

    private func read(client: OCSessionClient, showList: Bool, visit: UUID) async {
        async let activity = client.activeInventory()
        if showList {
            do {
                let page = try await client.list(parentID: "null", limit: 100, archived: false)
                guard canRead(visit, client.api) else { return }
                let sections = OCSidebarSections(page.rows)
                let channels = sections.channels.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
                chats = (sections.primary.map { [$0] } ?? []) + channels
                for chat in chats { known[chat.id] = chat }
                loaded = true
                lastList = .now
                problem = nil
                if shelf.save(chats: chats) { cache?.save(shelf) }
                publishAsks()
            } catch {
                guard canRead(visit, client.api) else { return }
                problem = Self.explain(error)
            }
        }

        do {
            let active = try await activity
            guard canRead(visit, client.api) else { return }
            let running = Set(active.rows.keys)
            activeSessions = active.complete ? running : activeSessions.union(running)
            let current = round
            Task {
                guard canRead(visit, client.api), await adopt(running, client: client), current == round else { return }
                let chats = Set(running.map { root(of: $0)?.id ?? $0 })
                busy = active.complete ? chats : busy.union(chats)
                publishAsks()
            }
        } catch {
            guard canRead(visit, client.api) else { return }
            problem = Self.explain(error)
        }
    }

    /// Learns these conversations and the ones above them. False once this sign-in is gone.
    private func adopt(_ ids: Set<String>, client: OCSessionClient) async -> Bool {
        guard let visit = foreground, let lookups, canRead(visit, client.api) else { return false }
        let found = await OCWatchReads.resolve(ids, known: known) { id in await lookups.session(id) }
        guard canRead(visit, client.api) else { return false }
        for (id, row) in found where known[id] == nil { known[id] = row }
        return true
    }

    private func publishAsks() {
        rehomeFolderlessAsks()
        let pending = decisions.rows.keys.sorted().flatMap { directory -> [(WatchAsk.Kind, OCValue, String)] in
            guard let value = decisions.rows[directory] else { return [] }
            return (value.permissions ?? []).filter { item in
                let owner = item["sessionID"].string ?? ""
                return !unverifiedApprovals.contains(owner) ||
                    approvalsAfterInterrupt[owner]?.contains(item["id"].string ?? "") == true
            }
                .map { (.permission, $0, directory) } +
                (value.forms ?? []).filter { ["", "pending"].contains($0["state"]["status"].string ?? "") }
                    .map { (.question, $0, directory) }
        }
        var seen = Set<String>()
        asks = pending.compactMap { kind, row, directory in
            guard let id = row["id"].string, let owner = row["sessionID"].string,
                  seen.insert(id).inserted else { return nil }
            return WatchAsk(id: id, sessionID: owner, directory: directory,
                            chat: root(of: owner)?.sidebarTitle ?? "Unbound", kind: kind, raw: row)
        }
        var listed = Set(chats.map(\.id))
        pendingChats = asks.compactMap { ask in
            guard let chat = root(of: ask.sessionID), chat.isSidebarRoot, chat.archivedAt == nil,
                  listed.insert(chat.id).inserted else { return nil }
            return chat
        }
        // A live list that now holds this request answers an earlier failed lookup.
        for ask in asks {
            if askLookups[ask.id] != .checking { askLookups.removeValue(forKey: ask.id) }
        }
    }

    /// Places a request opened before its folder was known once the server tells us the folder.
    private func rehomeFolderlessAsks() {
        guard let folderless = decisions.rows[""] else { return }
        let lists: [(OCWatchDecisionBook.Kind, [OCValue])] = [
            (.permission, folderless.permissions ?? []), (.form, folderless.forms ?? []),
        ]
        for (kind, items) in lists {
            for item in items {
                guard let id = item["id"].string, let owner = item["sessionID"].string,
                      let directory = known[owner]?.directory ?? root(of: owner)?.directory,
                      !directory.isEmpty else { continue }
                decisions.close(kind, id: id, owner: owner)
                decisions.open(kind, in: directory, item: item)
            }
        }
    }

    private static let notLinked = String(localized: "Connect this Watch to your iPhone first.")
    static let otherServer = String(localized: "This alert came from another server. Open that server in Unbound on your iPhone, then connect again.")

    /// Why this Watch's server doesn't have a request. Asked only after looking for it there.
    private func cameFromOtherServer(_ target: OCApprovalTarget) -> Bool {
        if case .other? = link?.server(for: target, handoff: phoneHandoff) { true } else { false }
    }

    /// Checks again on the server this Watch just connected to.
    private func retryLookups() {
        for id in askLookups.keys { retryApprovalLookup(id) }
    }

    /// Done on a failed open forgets that failure, not the request.
    func dismissApprovalLookup(_ id: String) {
        // The call it was opened over can end, which moves the request to the main screens.
        if askLookups[id] != .checking, path.last != .ask(id) { askLookups.removeValue(forKey: id) }
    }

    func root(of id: String) -> OCSession? {
        var session = known[id]
        var seen = Set<String>()
        while let parent = session?.parentID, seen.insert(parent).inserted, let above = known[parent] { session = above }
        return session
    }

    /// What a chat and its tasks wait for.
    func asks(in chat: String) -> [WatchAsk] { asks.filter { root(of: $0.sessionID)?.id == chat } }

    func askLookup(_ id: String) -> AskLookup? { askLookups[id] }

    /// Opens the exact request an alert was about, fetching it directly when it isn't loaded yet.
    /// True once the request is shown or known to be settled; false when it couldn't be checked.
    @discardableResult
    func openApproval(_ target: OCApprovalTarget) async -> Bool {
        show(target, as: .checking)
        // Verify the exact request on the server before showing its buttons or calling it settled.
        await beginApprovalLookup(target, replacing: false).value
        return askLookups[target.requestID] == nil
    }

    /// The Watch's own server doesn't have this request, so connect to the one the iPhone uses now.
    func connectAgain(for target: OCApprovalTarget) async {
        show(target, as: .otherServer)
        await connect()
    }

    private func show(_ target: OCApprovalTarget, as lookup: AskLookup) {
        approvalNotice = nil
        approvalTargets[target.requestID] = target
        askLookups[target.requestID] = lookup
        if call != nil {
            // The call goes on, so its screen shows the request.
            if callPath.last != target.requestID { callPath = [target.requestID] }
        } else if path.last != .ask(target.requestID) {
            path = [.ask(target.requestID)]
        }
    }

    func retryApprovalLookup(_ id: String) {
        guard let target = approvalTargets[id] else { return }
        askLookups[id] = .checking
        _ = beginApprovalLookup(target, replacing: true)
    }

    private func beginApprovalLookup(_ target: OCApprovalTarget, replacing: Bool) -> Task<Void, Never> {
        if !replacing, let running = approvalLookups[target.requestID] { return running.task }
        let token = UUID()
        let task = Task { [weak self] in
            await self?.lookupApproval(target)
            if let self, self.approvalLookups[target.requestID]?.token == token {
                self.approvalLookups.removeValue(forKey: target.requestID)
            }
        }
        approvalLookups[target.requestID] = (token, task)
        return task
    }

    private func lookupApproval(_ target: OCApprovalTarget) async {
        let id = target.requestID
        guard let client else {
            askLookups[id] = .failed(Self.notLinked)
            return
        }
        let api = client.api
        func current() -> Bool { api.scopeID == self.api?.scopeID && askLookups[id] == .checking }
        let kind: OCWatchDecisionBook.Kind = target.kind == .permission ? .permission : .form
        var revision = decisions.revision
        let found: OCValue?
        do {
            found = try await OCApprovalResponder(client: client).waiting(target) { revision = decisions.revision }
        } catch {
            if current() { askLookups[id] = .failed(Self.explain(error)) }
            return
        }
        guard current() else { return }
        guard let row = found else {
            if cameFromOtherServer(target) {
                askLookups[id] = .otherServer
            } else {
                askLookups.removeValue(forKey: id)
                decisions.close(kind, id: id, owner: target.sessionID)
                publishAsks()
            }
            return
        }
        // Resolve the session (and the chat above it) before choosing a folder, so a
        // folderless alert still lands in a folder the inventory knows about.
        let missing = Set([target.sessionID, target.conversationID].filter { id in
            known[id] == nil || known[id]?.directory == nil || (id == target.sessionID && known[id]?.parentID != nil)
        })
        if !missing.isEmpty {
            let found = await OCWatchReads.resolve(missing, known: known) { id in
                await OCAPI.$readTimeout.withValue(3) { try? await client.session(id) }
            }
            guard current() else { return }
            for (id, resolved) in found { known[id] = resolved }
        }
        let sessionFolder = known[target.sessionID]?.directory
            ?? root(of: target.sessionID)?.directory
            ?? known[target.conversationID]?.directory
            ?? chats.first { $0.id == target.conversationID }?.directory
        let folder = sessionFolder ?? target.directory ?? ""
        // Something happened to this request while it was being read, so ask the server once more.
        guard decisions.open(kind, in: folder, item: row, since: revision) else { return await lookupApproval(target) }
        // It was just confirmed open on the server, even if the tool was interrupted earlier.
        approvalsAfterInterrupt[target.sessionID, default: []].insert(id)
        askLookups.removeValue(forKey: id)
        publishAsks()
    }

    /// Answers the exact request an alert action belongs to, and reports what happened.
    /// The notification center calls this, so no screen can cancel it.
    func performApprovalAction(_ target: OCApprovalTarget, _ action: OCApprovalAction) async -> OCApprovalOutcome {
        let notice = WatchApprovalNotice(target: target)
        approvalNotice = notice
        var outcome = OCApprovalOutcome.failed(Self.notLinked)
        var otherServer = false
        if let client {
            outcome = await OCApprovalResponder(client: client).answer(target: target, action: action)
            if outcome == .alreadyAnswered, cameFromOtherServer(target) {
                outcome = .failed(Self.otherServer)
                otherServer = true
            } else if !outcome.stillOpen, api?.scopeID == client.api.scopeID {
                decisions.close(.permission, id: target.requestID, owner: target.sessionID)
                askLookups.removeValue(forKey: target.requestID)
                publishAsks()
            }
        }
        // An answer that didn't go through is always shown, even if its progress was swiped away.
        if approvalNotice?.id == notice.id || outcome.stillOpen {
            approvalNotice = WatchApprovalNotice(id: notice.id, outcome: outcome, target: target, otherServer: otherServer)
        }
        WKInterfaceDevice.current().play(outcome.stillOpen ? .failure : .success)
        return outcome
    }

    func showApprovalFailure(_ message: String) {
        approvalNotice = WatchApprovalNotice(outcome: .failed(message))
        WKInterfaceDevice.current().play(.failure)
    }

    /// Returns what the owner should know when the request went through but Always allow wasn’t kept.
    func answer(_ ask: WatchAsk, _ decision: OCPermissionDecision) async throws -> String? {
        guard let client else { throw OCError("Connect your Watch first.") }
        let grant = decision == .always ? ask.grant : nil
        // Answer first, because a configuration change can cancel an open request.
        do {
            try await client.answerPermission(ask.sessionID, requestID: ask.id, decision: grant == nil ? decision : .once,
                                              message: decision.feedback)
        } catch {
            // Answered on the iPhone first: the screen then says so instead of offering the buttons again.
            let target = OCApprovalTarget(conversationID: ask.sessionID, sessionID: ask.sessionID,
                                          requestID: ask.id, kind: .permission)
            if await OCApprovalResponder(client: client, limit: .zero).isSettled(target), api?.scopeID == client.api.scopeID {
                decisions.close(.permission, id: ask.id, owner: ask.sessionID)
                publishAsks()
            }
            throw error
        }
        guard api?.scopeID == client.api.scopeID else { return nil }
        decisions.close(ask.kind == .permission ? .permission : .form, id: ask.id, owner: ask.sessionID)
        publishAsks()
        guard let grant else { return nil }
        do {
            _ = try await grant.save(api: client.api)
            return nil
        } catch { return "It may ask again next time. " + Self.explain(error) }
    }

    func answer(_ ask: WatchAsk, _ values: [String: OCValue]) async throws {
        guard let client else { return }
        let directory = OCWatchQuestionFlow.answerDirectory(sessionID: ask.sessionID, folder: ask.directory)
        try await client.answerForm(ask.sessionID, formID: ask.id, directory: directory, values: .object(values))
        guard api?.scopeID == client.api.scopeID else { return }
        decisions.close(ask.kind == .permission ? .permission : .form, id: ask.id, owner: ask.sessionID)
        publishAsks()
    }

    func talk(in chat: OCSession?) {
        guard call == nil, let chat = chat ?? everything else { return }
        faceVoice.cancel()
        faceVoiceChat = nil
        faceVoiceProblem = nil
        let call = WatchCall(model: self, chat: chat)
        self.call = call
        call.start()
    }

    func openFaceVoice(_ url: URL) {
        let inCall = call.map { $0.phase != .ended } ?? false
        guard faceVoice.receive(url, linked: api != nil, inCall: inCall, now: .now) != nil else { return }
        call = nil
        faceVoiceChat = nil
        faceVoiceProblem = nil
        path.removeAll()
    }

    func faceVoiceSceneChanged(_ scene: OCWatchVoiceLaunch.Scene) {
        finishFaceVoice(faceVoice.sceneChanged(to: scene, now: .now))
        if faceVoice.deadline == nil { faceVoiceChat = nil }
        if scene == .background, call?.phase == .connecting {
            call?.end("Live voice didn’t start before you left the app.")
        }
    }

    func retryCall(_ ended: WatchCall) {
        guard call === ended, ended.canRetry else { return }
        call = nil
        talk(in: ended.chat)
    }

    func checkFaceVoice(_ request: ContinuousClock.Instant) async {
        guard let client else { return }
        do {
            let chat = try await faceScope(using: client)
            guard !Task.isCancelled, faceVoice.deadline == request, api?.scopeID == client.api.scopeID else { return }
            faceVoiceChat = chat
            finishFaceVoice(faceVoice.checked(chat == nil ? .noConversation : .ready, for: request, now: .now))
        } catch {
            guard !Task.isCancelled, faceVoice.deadline == request, api?.scopeID == client.api.scopeID else { return }
            finishFaceVoice(faceVoice.checked(.offline(Self.explain(error)), for: request, now: .now))
        }
    }

    /// An automatic call must have the actual Everything conversation, even outside the first sidebar page.
    /// Do not wait for unrelated activity and approval requests to finish loading.
    private func faceScope(using client: OCSessionClient) async throws -> OCSession? {
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await client.list(parentID: "null", cursor: cursor, limit: 100, archived: false)
            if let chat = page.rows.first(where: { $0.appearance.primary && $0.archivedAt == nil }) {
                return chat.directory == nil ? nil : chat
            }
            cursor = page.next
        } while cursor.map({ seen.insert($0).inserted }) == true
        return nil
    }

    func expireFaceVoice(_ request: ContinuousClock.Instant) {
        finishFaceVoice(faceVoice.expire(request, now: .now))
    }

    func retryConnection() async {
        faceVoiceProblem = nil
        await refresh(force: true)
    }

    private func finishFaceVoice(_ result: OCWatchVoiceLaunch.Result?) {
        guard let result else { return }
        let chat = faceVoiceChat
        faceVoiceChat = nil
        switch result {
        case .start:
            if let chat { talk(in: chat) }
        case .unavailable(.offline(let reason)):
            problem = reason
            faceVoiceProblem = reason
        case .unavailable(.noConversation), .unavailable(.ready), .timedOut:
            faceVoiceProblem = String(localized: "Try Live voice again when Everything is ready.")
        }
    }

    static func explain(_ error: any Error) -> String {
        if let error = error as? OCError {
            return error.status == 401 ? "This Watch isn’t signed in anymore. Connect it again in Settings." : error.localizedDescription
        }
        return "Your Watch can’t reach your server right now."
    }
}

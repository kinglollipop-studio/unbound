import SwiftUI

/// Client models and RPC bridge for the optional `@unbound/opencode-proactive` plugin.
/// Gracefully hides all UI with zero errors when the plugin is not installed.
enum OCProactive {
    static let pluginID = "unbound.proactive"

    struct Settings: Equatable, Sendable {
        let revision: Int
        let proactiveModel: OCModelReference?

        init(revision: Int = 0, proactiveModel: OCModelReference? = nil) {
            self.revision = revision
            self.proactiveModel = proactiveModel
        }

        init(_ value: OCValue) {
            revision = value["revision"].int ?? 0
            proactiveModel = OCModelReference(native: value["proactiveModel"])
        }
    }

    struct BriefItem: Identifiable, Equatable, Sendable {
        let id: String
        let kind: String
        let directory: String
        let channelID: String?
        let channelTitle: String
        let sessionID: String?
        let title: String
        let detail: String
        let synthesizedModel: String?
        let updatedAt: Date

        var scopedID: String { "\(directory)::\(channelID ?? "project")::\(id)" }

        init?(_ value: OCValue, directory: String) {
            guard let id = value["id"].string, !id.isEmpty,
                  let title = value["title"].string, !title.isEmpty else { return nil }
            self.id = id
            kind = value["kind"].string ?? "info"
            self.directory = directory
            channelID = value["channelID"].string
            channelTitle = value["channelTitle"].string ?? "Project"
            sessionID = value["sessionID"].string
            self.title = title
            detail = value["detail"].string ?? ""
            synthesizedModel = value["synthesizedModel"].string
            let ms = value["updatedAt"].int ?? 0
            updatedAt = Date(timeIntervalSince1970: Double(ms) / 1000)
        }
    }

    struct Suggestion: Identifiable, Equatable, Sendable {
        enum Status: String, Sendable {
            case open, started, snoozed, dismissed
        }

        let id: String
        let projectDirectory: String
        let channelID: String
        let channelTitle: String
        let title: String
        let detail: String
        let evidence: String
        let sourceKind: String
        let actionPrompt: String
        /// The part of the text the owner may change. Only a plugin that accepts
        /// an edited text sends it. It keeps its safety rules around the edit.
        let editablePrompt: String?
        let childSessionID: String
        let promptMessageID: String
        let status: Status
        let lastError: String?
        let steps: [String]
        /// How much the server thinks it matters. Older plugins don't send one.
        let rank: Int
        let createdAt: Date?
        let updatedAt: Date

        var scopedKey: String { "\(projectDirectory)::\(channelID)::\(id)" }

        /// A passive refresh may update a timestamp as a snooze expires.
        /// A changed prompt, destination or receipt must require a new review.
        func canStart(from reviewed: Self) -> Bool {
            status == .open && reviewed.status == .open &&
                projectDirectory == reviewed.projectDirectory && id == reviewed.id &&
                channelID == reviewed.channelID && title == reviewed.title &&
                actionPrompt == reviewed.actionPrompt && childSessionID == reviewed.childSessionID &&
                promptMessageID == reviewed.promptMessageID && evidence == reviewed.evidence &&
                editablePrompt == reviewed.editablePrompt && steps == reviewed.steps && detail == reviewed.detail && sourceKind == reviewed.sourceKind
        }

        func matchesStarted(_ reviewed: Self) -> Bool {
            status == .started && reviewed.status == .open && scopedKey == reviewed.scopedKey &&
                childSessionID == reviewed.childSessionID && promptMessageID == reviewed.promptMessageID &&
                actionPrompt == reviewed.actionPrompt
        }

        func deliveredPrompt(for edit: String) -> String? {
            guard let editablePrompt else { return nil }
            // The plugin strips literal tags from background edits before sending.
            let delivered = sourceKind == "background"
                ? edit.replacingOccurrences(of: #"</?(?=[A-Za-z]+>)(?i:suggestion)>"#, with: "", options: .regularExpression)
                : edit
            if editablePrompt == actionPrompt { return delivered }
            // Use the rules from the reviewed card when checking the actual message.
            guard let range = actionPrompt.range(of: editablePrompt, options: .literal) else { return nil }
            return actionPrompt.replacingCharacters(in: range, with: delivered)
        }

        init?(_ value: OCValue, fallbackDirectory: String) {
            guard let id = value["id"].string, !id.isEmpty,
                  let channelID = value["channelID"].string, !channelID.isEmpty,
                  let title = value["title"].string, !title.isEmpty,
                  let childSessionID = value["childSessionID"].string, !childSessionID.isEmpty,
                  let promptMessageID = value["promptMessageID"].string, !promptMessageID.isEmpty,
                  let status = Status(rawValue: value["status"].string ?? "") else { return nil }
            self.id = id
            projectDirectory = value["projectDirectory"].string ?? fallbackDirectory
            self.channelID = channelID
            channelTitle = value["channelTitle"].string ?? "Channel"
            self.title = title
            detail = value["detail"].string ?? ""
            evidence = value["evidence"].string ?? ""
            sourceKind = value["sourceKind"].string ?? "native"
            actionPrompt = value["actionPrompt"].string ?? title
            editablePrompt = value["prompt"].string.flatMap { $0.isEmpty ? nil : $0 }
            self.childSessionID = childSessionID
            self.promptMessageID = promptMessageID
            self.status = status
            lastError = value["lastError"].string
            steps = value["steps"].array.compactMap(\.string).filter { !$0.isEmpty }
            rank = value["rank"].int ?? 0
            createdAt = value["createdAt"].int.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
            let ms = value["updatedAt"].int ?? 0
            updatedAt = Date(timeIntervalSince1970: Double(ms) / 1000)
        }
    }

    struct ProjectOverview: Equatable, Sendable {
        let directory: String
        let settings: Settings
        let stateHash: String
        let lastCheckedAt: Date?
        let morningBrief: [BriefItem]
        var suggestions: [Suggestion]
        var incomplete = false
        var recentOnly = false
    }

    struct CombinedOverview: Equatable, Sendable {
        let morningBrief: [BriefItem]
        var suggestions: [Suggestion]
        let orderedDirectories: [String]
        var overviewsByDirectory: [String: ProjectOverview]
        let lastCheckedAt: Date?

        func overview(for directory: String?) -> ProjectOverview? {
            if let directory, let match = overviewsByDirectory[directory] { return match }
            return orderedDirectories.compactMap { overviewsByDirectory[$0] }.first
        }

        var incomplete = false
        var recentOnly: Bool { overviewsByDirectory.values.contains(where: \.recentOnly) }
        var primaryDirectory: String? { overview(for: nil)?.directory }
        var primarySettings: Settings? { overview(for: nil)?.settings }
    }

    enum LoadState: Equatable, Sendable {
        case unavailable
        case failed
        case available(CombinedOverview)

        mutating func removeConfirmed(_ card: Suggestion) {
            guard case .available(var overview) = self else { return }
            func isOpenCard(_ candidate: Suggestion) -> Bool {
                candidate.status == .open && candidate.scopedKey == card.scopedKey
            }
            overview.suggestions.removeAll(where: isOpenCard)
            overview.overviewsByDirectory[card.projectDirectory]?.suggestions.removeAll(where: isOpenCard)
            self = .available(overview)
        }

        var readIssue: String? {
            switch self {
            case .failed: String(localized: "Couldn’t update suggestions. Try again.")
            case .available(let overview) where overview.incomplete:
                String(localized: "Some suggestions are missing. Try again.")
            default: nil
            }
        }
    }
}

struct OCProactiveClient: Sendable {
    let api: OCAPI

    func call(_ method: String, directory: String, input: OCValue = [:]) async throws -> OCValue {
        let res = try await api.send(
            "POST",
            "/api/rpc/\(OCProactive.pluginID)/\(method)",
            body: ["input": input],
            query: OCAPI.location(directory)
        )
        let out = res["output"]
        guard case .object = out else { throw OCError("The check-in response was incomplete.") }
        return out
    }

    private func isUnavailable(_ error: Error) -> Bool {
        guard let oc = error as? OCError else { return false }
        return oc.rpcUnavailable || [404, 405, 501].contains(oc.status ?? 0)
    }

    func overview(directory: String, channelID: String?, daily: Bool = false) async throws -> OCProactive.ProjectOverview? {
        var input: OCValue = [:]
        if let channelID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !channelID.isEmpty {
            input["channelID"] = .string(channelID)
        }
        do {
            let out: OCValue
            do {
                out = try await call(daily ? "getDailyBrief" : "getOverview", directory: directory, input: input)
            } catch let error as OCError where error.rpcUnavailable {
                // A cold location may receive its first request before the plugin
                // has registered. Only repeat the read if the native inventory
                // confirms this plugin has now started here.
                try Task.checkCancellation()
                let inventory = try await api.get("/api/plugin", query: OCAPI.location(directory))
                guard inventory["location"]["directory"].string == directory,
                      case let .array(entries) = inventory["data"] else {
                    throw OCError("Couldn’t check this project’s plugins.")
                }
                guard let row = entries.first(where: { $0["id"].string == OCProactive.pluginID }) else { return nil }
                guard row["state"]["status"].string == "active" else {
                    throw OCError("Check-ins are reconnecting.")
                }
                do {
                    out = try await call(daily ? "getDailyBrief" : "getOverview", directory: directory, input: input)
                } catch let retry as OCError where retry.rpcUnavailable {
                    throw OCError("Check-ins are reconnecting.")
                }
            }
            guard let hash = out["stateHash"].string, let dir = out["directory"].string,
                  dir == directory, case .array = out["morningBrief"], case .array = out["suggestions"] else {
                throw OCError("OpenCode couldn’t verify the project for this check-in.")
            }
            let brief = out["morningBrief"].array.compactMap { OCProactive.BriefItem($0, directory: dir) }
            let suggestions = out["suggestions"].array.compactMap { OCProactive.Suggestion($0, fallbackDirectory: dir) }
            guard channelID == nil || out["channelID"].string == channelID,
                  suggestions.count == out["suggestions"].array.count,
                  brief.count == out["morningBrief"].array.count,
                  suggestions.allSatisfy({ $0.projectDirectory == dir && (channelID == nil || $0.channelID == channelID) }),
                  brief.allSatisfy({ channelID == nil || $0.channelID == nil || $0.channelID == channelID }) else {
                throw OCError("These updates belong to a different conversation. Refresh to check again.")
            }
            let lastMs = out["lastCheckedAt"].int
            return OCProactive.ProjectOverview(
                directory: dir,
                settings: OCProactive.Settings(out["settings"]),
                stateHash: hash,
                lastCheckedAt: lastMs.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                morningBrief: brief,
                suggestions: suggestions,
                incomplete: out["incomplete"].bool == true, recentOnly: out["recentOnly"].bool == true
            )
        } catch {
            if isUnavailable(error) { return nil }
            throw error
        }
    }

    /// Fans out across distinct project directories for `Everything` (max 4 concurrent)
    /// or queries a single project directory when viewing one channel.
    func combinedOverview(directories: [String], channelID: String?, daily: Bool = false) async -> OCProactive.LoadState {
        var unique: [String] = []
        for dir in directories where !dir.isEmpty && dir.hasPrefix("/") {
            if !unique.contains(dir) { unique.append(dir) }
        }
        guard !unique.isEmpty else { return .unavailable }

        var results: [OCProactive.ProjectOverview] = []
        var failed = false
        await withTaskGroup(of: (OCProactive.ProjectOverview?, Bool).self) { group in
            var remaining = unique.makeIterator()
            func enqueue() {
                guard !Task.isCancelled, let dir = remaining.next() else { return }
                group.addTask {
                    do { return (try await overview(directory: dir, channelID: channelID, daily: daily), false) }
                    catch { return (nil, true) }
                }
            }
            for _ in 0..<4 { enqueue() }
            while let (item, error) = await group.next() {
                if let item { results.append(item) }
                if error { failed = true }
                enqueue()
            }
        }
        guard !results.isEmpty else { return failed ? .failed : .unavailable }
        var merged = Self.merge(results, orderedDirectories: unique)
        merged.incomplete = failed || results.count != unique.count || results.contains(where: \.incomplete)
        return .available(merged)
    }

    static func merge(_ overviews: [OCProactive.ProjectOverview], orderedDirectories: [String]? = nil) -> OCProactive.CombinedOverview {
        var byDirectory: [String: OCProactive.ProjectOverview] = [:]
        for ov in overviews {
            byDirectory[ov.directory] = ov
        }
        let ordered: [String]
        if let orderedDirectories {
            ordered = orderedDirectories.filter { byDirectory[$0] != nil }
        } else {
            ordered = overviews.map(\.directory)
        }
        var seenBrief = Set<String>()
        var brief: [OCProactive.BriefItem] = []
        var seenSug = Set<String>()
        var suggestions: [OCProactive.Suggestion] = []
        var latestCheck: Date?

        for dir in ordered {
            guard let ov = byDirectory[dir] else { continue }
            if let checked = ov.lastCheckedAt, (latestCheck == nil || checked > latestCheck!) {
                latestCheck = checked
            }
            for item in ov.morningBrief where seenBrief.insert(item.scopedID).inserted {
                brief.append(item)
            }
            for sug in ov.suggestions where seenSug.insert(sug.scopedKey).inserted {
                suggestions.append(sug)
            }
        }
        brief.sort { $0.updatedAt > $1.updatedAt }
        suggestions.sort {
            if $0.status != $1.status { return $0.status == .open }
            if $0.status == .open, $0.rank != $1.rank { return $0.rank > $1.rank }
            return $0.updatedAt > $1.updatedAt
        }
        return OCProactive.CombinedOverview(
            morningBrief: brief,
            suggestions: suggestions,
            orderedDirectories: ordered,
            overviewsByDirectory: byDirectory,
            lastCheckedAt: latestCheck
        )
    }

    func refresh(directory: String, channelID: String? = nil, synthesize: Bool = false) async throws {
        var input: OCValue = ["synthesize": .bool(synthesize)]
        if let channelID = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !channelID.isEmpty {
            input["channelID"] = .string(channelID)
        }
        let response = try await call("refreshSuggestions", directory: directory, input: input)
        guard response["directory"].string == directory, response["ok"].bool == true,
              channelID == nil || response["channelID"].string == channelID else {
            throw OCError("Some activity couldn’t be checked. Try again to finish the brief.")
        }
        if response["synthesisError"].string?.isEmpty == false {
            throw OCError("The project check finished, but the selected model couldn’t summarize it.")
        }
    }

    /// Returns the local return time for a confirmed snooze.
    @discardableResult
    func perform(_ action: OCProposalAction, on card: OCProactive.Suggestion,
                 prompt: String? = nil) async throws -> Date? {
        // Re-read only this suggestion’s own channel. Projected cards have no
        // saved state yet, and a different device may already have acted.
        let current = try await overview(directory: card.projectDirectory, channelID: card.channelID, daily: true)
        guard let saved = current?.suggestions.first(where: { $0.scopedKey == card.scopedKey }),
              saved.canStart(from: card) || (action == .start && saved.matchesStarted(card)) else {
            throw OCError("This suggestion has changed. Go back to see the latest version.")
        }
        try Task.checkCancellation()
        let target: OCValue = ["cardID": .string(card.id), "channelID": .string(card.channelID)]
        if action != .start {
            var input = target
            input["action"] = action == .hide ? "dismiss" : "snooze"
            if let milliseconds = action.snoozeMilliseconds() { input["snoozeMs"] = .number(Decimal(milliseconds)) }
            let response = try await call("actOnSuggestion", directory: card.projectDirectory, input: input)
            let updated = response["card"]
            guard response["ok"].bool == true, updated["id"].string == card.id,
                  updated["channelID"].string == card.channelID,
                  updated["projectDirectory"].string == card.projectDirectory,
                  updated["status"].string == (action == .hide ? "dismissed" : "snoozed") else {
                throw OCError("Couldn’t confirm the change. Refresh suggestions to check.")
            }
            guard let end = updated["snoozedUntil"].int, let savedAt = updated["updatedAt"].int, end > savedAt,
                  case .snooze = action else { return nil }
            // Count from the reply so clock differences cannot wake the board early.
            return Date.now.addingTimeInterval((Double(end) - Double(savedAt)) / 1_000)
        }
        var input = target
        if let prompt { input["prompt"] = .string(prompt) }
        let out = try await call("startSuggestion", directory: card.projectDirectory, input: input)
        guard out["ok"].bool == true,
              out["childSessionID"].string == card.childSessionID,
              out["promptMessageID"].string == card.promptMessageID,
              out["parentID"].string == card.channelID else {
            throw OCError("Couldn’t confirm the new task. Open Tasks to check before trying again.")
        }
        return nil
    }

    /// The plugin has no separate restore. A snooze that ends at once reopens a hidden suggestion.
    func restore(_ card: OCProactive.Suggestion) async throws {
        let input: OCValue = ["cardID": .string(card.id), "channelID": .string(card.channelID),
                              "action": "snooze", "snoozeMs": 1]
        let response = try await call("actOnSuggestion", directory: card.projectDirectory, input: input)
        let updated = response["card"]
        guard response["ok"].bool == true, updated["id"].string == card.id,
              updated["channelID"].string == card.channelID,
              updated["projectDirectory"].string == card.projectDirectory,
              updated["status"].string == "snoozed" else {
            throw OCError("Couldn’t confirm the change. Refresh suggestions to check.")
        }
    }
}

struct OCProactiveSectionView: View {
    let workspace: OCWorkspace
    let channels: [OCSession]
    let selectedChannel: OCSession?
    let channelID: String?
    let refreshRevision: Int
    let onStarted: () -> Void
    var onSuggestions: ((Bool) -> Void)?
    var typing: (Bool) -> Void = { _ in }
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocOutOfSight) private var outOfSight

    private struct BoardScope: Hashable {
        let server: UUID
        let channelID: String?
        let directories: [String]
    }

    @Environment(\.duetPalette) private var palette
    @State private var state: OCProactive.LoadState = .unavailable
    @State private var observedScope: BoardScope?
    @State private var loadedScope: BoardScope?
    @State private var startingIDs: Set<String> = []
    @State private var checking: BoardScope?
    @State private var issue: String?
    @State private var collapsedSuggestions = false
    @State private var moreSuggestions = false
    @State private var readFailed = false
    @State private var notice: String?
    @State private var lastRead: UUID?
    @State private var checkedScope: BoardScope?

    private var client: OCProactiveClient { OCProactiveClient(api: workspace.api) }

    private var projectChannels: [OCSession] {
        let active = channels.filter { $0.isSidebarRoot && $0.archivedAt == nil && $0.directory?.isEmpty == false }
        let explicit = active.filter(\.isSidebarChannel)
        return explicit.isEmpty ? active : explicit
    }

    private var requestedChannelID: String? {
        guard let raw = channelID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    private var activeRootChannel: OCSession? {
        guard let requestedID = requestedChannelID else { return nil }
        let match = channels.first(where: { $0.id == requestedID })
            ?? (selectedChannel?.id == requestedID ? selectedChannel : nil)
        guard let match, match.parentID == nil, match.archivedAt == nil else {
            return nil
        }
        return match
    }

    private var targetDirectories: [String] {
        if requestedChannelID != nil {
            guard let dir = activeRootChannel?.directory, !dir.isEmpty else { return [] }
            return [dir]
        }
        var dirs: [String] = []
        for ch in projectChannels {
            if let dir = ch.directory, !dir.isEmpty, !dirs.contains(dir) {
                dirs.append(dir)
            }
        }
        return dirs
    }

    private var boardScope: BoardScope {
        BoardScope(server: workspace.api.scopeID, channelID: requestedChannelID, directories: targetDirectories)
    }

    private var readKey: String {
        let tasks = loadedScope == boardScope && state == .unavailable ? 0 : workspace.taskRevision
        return "\(boardScope)|\(workspace.proactiveRevision)|\(tasks)|\(workspace.isOnline)"
    }

    private var overview: OCProactive.CombinedOverview? {
        guard loadedScope == boardScope, case .available(let overview) = state else { return nil }
        return overview
    }

    private var open: [OCProactive.Suggestion] {
        overview?.suggestions.filter { $0.status == .open && owns($0) } ?? []
    }

    private var readIssue: String? {
        guard observedScope == boardScope else { return nil }
        if readFailed { return OCProactive.LoadState.failed.readIssue }
        return loadedScope == boardScope ? state.readIssue : nil
    }

    static func isActive(phase: ScenePhase, online: Bool, outOfSight: Bool) -> Bool {
        phase == .active && online && !outOfSight
    }

    var body: some View {
        let active = Self.isActive(phase: phase, online: workspace.isOnline, outOfSight: outOfSight)
        VStack(alignment: .leading, spacing: 6) {
            if let overview {
                if !open.isEmpty { suggestions(open, incomplete: overview.incomplete) }
                if let notice, !readFailed, issue == nil {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(palette.warn)
                }
                OCHiddenSuggestionNotice(workspace: workspace, owns: { owns($0) })
            }
            if let problem = readIssue {
                Button {
                    Task { if lastRead == nil { await reload() } }
                } label: {
                    Label(problem, systemImage: "arrow.clockwise")
                        .font(.footnote).foregroundStyle(palette.warn)
                }
                .buttonStyle(.plain)
                .disabled(!workspace.isOnline || lastRead != nil)
            }
        }
        .onChange(of: boardScope, initial: true) { _, scope in
            observedScope = scope
            loadedScope = nil
            readFailed = false
            lastRead = nil
            moreSuggestions = false
            collapsedSuggestions = false
            notice = nil
            issue = nil
        }
        .onReceive(workspace.suggestions.confirmedChanges) { card in
            removeConfirmed(card, on: workspace.api.scopeID)
        }
        .onChange(of: !open.isEmpty, initial: true) { _, value in onSuggestions?(value) }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { notice = nil }
        }
        .modifier(OCTaskRefresh(active: active, signal: readKey) {
            await reload()
        })
        .task(id: outOfSight ? nil : boardScope) {
            // One project is quick to look through, so its next steps are current when Tasks opens.
            guard !outOfSight, requestedChannelID != nil, checkedScope != boardScope else { return }
            await check()
            if !Task.isCancelled { checkedScope = boardScope }
        }
        .onChange(of: refreshRevision) { _, _ in
            guard !outOfSight else { return }
            Task { await check() }
        }
    }

    private func suggestions(_ cards: [OCProactive.Suggestion], incomplete: Bool) -> some View {
        let server = workspace.api.scopeID
        return VStack(alignment: .leading, spacing: 6) {
            Button { collapsedSuggestions.toggle() } label: {
                HStack(spacing: 6) {
                    Text(incomplete ? "Showing \(cards.count) suggestions" : "Suggested · \(cards.count)").font(.subheadline)
                    Image(systemName: collapsedSuggestions ? "chevron.right" : "chevron.down").font(.caption2)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .foregroundStyle(palette.muted).buttonStyle(.plain)
            .accessibilityIdentifier("proactive.suggested")
            if !collapsedSuggestions {
                ForEach(cards.prefix(moreSuggestions ? cards.count : 2), id: \.scopedKey) { card in
                    if let proposal = workspace.proposals.opened(card, in: .suggestions) {
                        OCProposalCard(workspace: workspace, proposal: proposal, typing: typing, needsRefresh: readFailed,
                                       currentSuggestion: card, onConfirmed: { removeConfirmed(card, on: server) },
                                       collapse: { workspace.proposals.close(proposal, in: .suggestions) })
                            .padding(.bottom, 6)
                    } else {
                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: "lightbulb").foregroundStyle(palette.muted)
                            VStack(alignment: .leading, spacing: 4) {
                                Button { review(card) } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: card.title).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                                        Text(verbatim: card.detail).font(.subheadline).lineLimit(3).foregroundStyle(palette.muted)
                                        if requestedChannelID == nil {
                                            Text(verbatim: card.channelTitle).font(.caption).foregroundStyle(palette.accentInk)
                                        }
                                        if card.sourceKind == "model_proposal" {
                                            Label("Suggested by AI", systemImage: "sparkles")
                                                .font(.caption).foregroundStyle(palette.muted)
                                        }
                                    }
                                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(workspace.proposals.busy)
                                .accessibilityIdentifier("proactive.suggestion." + card.id)
                                HStack(spacing: 5) {
                                    Button {
                                        Task { await act(card, action: .start) }
                                    } label: {
                                        Text("Start").font(.subheadline.weight(.medium))
                                            .foregroundStyle(palette.primaryButtonForeground)
                                            .padding(.horizontal, 15).padding(.vertical, 7)
                                            .background(palette.primaryButtonBackground, in: Capsule())
                                            .frame(minWidth: 60, minHeight: 44).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("proactive.start." + card.id)
                                    .accessibilityActivationPoint(.center)
                                    Menu {
                                        Menu("Snooze", systemImage: "clock") {
                                            ForEach(OCSnooze.available(), id: \.self) { choice in
                                                Button(choice.title) {
                                                    let action = choice.action()
                                                    Task { await act(card, action: action) }
                                                }
                                            }
                                        }
                                        Button("Hide suggestion", systemImage: "eye.slash") {
                                            Task { await act(card, action: .hide) }
                                        }
                                    } label: { Image(systemName: "ellipsis").ocIconSize().frame(width: 44, height: 44).contentShape(Rectangle()) }
                                    .menuIndicator(.hidden).buttonStyle(.plain)
                                    .accessibilityLabel("More options for \(card.title)")
                                    if startingIDs.contains(card.scopedKey) { ProgressView().controlSize(.small) }
                                }
                                .disabled(!canAct(card))
                            }
                        }
                        .padding(.bottom, 6)
                    }
                }
                if cards.count > 2 {
                    let moreTitle: LocalizedStringKey = incomplete ? "Show more" : "See all \(cards.count) suggestions"
                    Button(moreSuggestions ? "Show fewer" : moreTitle) {
                        moreSuggestions.toggle()
                    }
                    .buttonStyle(.plain).font(.subheadline).foregroundStyle(palette.accentInk)
                    .frame(minHeight: 44).accessibilityIdentifier("proactive.more")
                }
            }
        }
    }

    func review(_ card: OCProactive.Suggestion) {
        guard owns(card) else { return }
        let origin = workspace.activeID ?? card.channelID
        workspace.proposals.show(OCProposedTask(card, originID: origin), in: .suggestions)
    }

    private func owns(_ card: OCProactive.Suggestion) -> Bool {
        if requestedChannelID != nil {
            return activeRootChannel?.id == card.channelID && activeRootChannel?.directory == card.projectDirectory
        }
        return projectChannels.contains { $0.id == card.channelID && $0.directory == card.projectDirectory }
    }

    private func canAct(_ card: OCProactive.Suggestion) -> Bool {
        guard owns(card), workspace.isOnline, !readFailed, !startingIDs.contains(card.scopedKey),
              let overview else { return false }
        return overview.suggestions.contains { $0.canStart(from: card) }
    }

    private func removeConfirmed(_ card: OCProactive.Suggestion, on server: UUID) {
        guard let scope = observedScope, scope.server == server, scope.directories.contains(card.projectDirectory),
              scope.channelID == nil || scope.channelID == card.channelID else { return }
        // An overview requested before confirmation can still contain the open card.
        lastRead = nil
        if loadedScope == scope { state.removeConfirmed(card) }
    }

    private func reload() async {
        let scope = boardScope
        guard !Task.isCancelled, !outOfSight, observedScope == scope, workspace.isOnline, !scope.directories.isEmpty else { return }
        let ticket = UUID()
        lastRead = ticket
        defer { if lastRead == ticket { lastRead = nil } }
        let refreshed = await client.combinedOverview(directories: scope.directories, channelID: scope.channelID)
        guard !Task.isCancelled, observedScope == scope, ticket == lastRead else { return }
        if case .failed = refreshed {
            readFailed = true
            notice = nil
            return
        }
        readFailed = false
        if case .available(let value) = refreshed, value.incomplete { notice = nil }
        state = refreshed
        loadedScope = scope
    }

    /// Looks through the project's recent work for next steps. Never calls a model.
    private func check() async {
        let scope = boardScope
        guard checking != scope, !outOfSight, workspace.isOnline else { return }
        checking = scope
        defer { if checking == scope { checking = nil } }
        for directory in scope.directories {
            guard observedScope == scope, !outOfSight, workspace.isOnline, !Task.isCancelled else { return }
            // A failed check leaves the suggestions as they were. The read below reports a lost server.
            try? await client.refresh(directory: directory, channelID: scope.channelID)
        }
        guard observedScope == scope, !Task.isCancelled else { return }
        await reload()
    }

    private func act(_ card: OCProactive.Suggestion, action: OCProposalAction) async {
        let scope = boardScope
        guard canAct(card), observedScope == scope else { return }
        startingIDs.insert(card.scopedKey)
        issue = nil
        notice = nil
        defer { startingIDs.remove(card.scopedKey) }
        do {
            if action == .start {
                guard await workspace.start(card, onConfirmed: { removeConfirmed(card, on: scope.server) }) else {
                    let problem = workspace.starts.all.first { $0.id == card.childSessionID }?.problem
                    // It is said here, where the button is.
                    workspace.starts.forget(card.childSessionID)
                    if observedScope == scope { issue = problem }
                    return
                }
                onStarted()
                if observedScope == scope { notice = "Started in " + card.channelTitle }
            } else {
                try await workspace.suggestions.change(card, action, workspace)
            }
            // The same suggestion can also be in the conversation.
            workspace.refreshSuggestions()
            if observedScope == scope { await reload() }
        } catch {
            if observedScope == scope { issue = OCServerSelection.explain(error) }
        }
    }
}

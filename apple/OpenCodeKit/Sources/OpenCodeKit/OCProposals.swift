import Foundation
import Observation
import SwiftUI

enum OCProposalAction: Equatable, Sendable {
    case start, snooze(until: Date), hide

    func snoozeMilliseconds(after now: Date = .now) -> Int? {
        guard case .snooze(let deadline) = self else { return nil }
        return max(1, Int(deadline.timeIntervalSince(now) * 1_000))
    }
}

/// How long a suggestion stays out of the way.
enum OCSnooze: CaseIterable {
    case laterToday, tomorrow, nextWeek

    var title: String {
        switch self {
        case .laterToday: String(localized: "Later today")
        case .tomorrow: String(localized: "Tomorrow")
        case .nextWeek: String(localized: "Next week")
        }
    }

    /// Three hours on, tomorrow at 9 or next Monday at 9. Later today is
    /// missing when three hours on is already another day.
    func end(after now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .laterToday:
            let later = now.addingTimeInterval(3 * 60 * 60)
            return calendar.isDate(later, inSameDayAs: now) ? later : nil
        case .tomorrow:
            guard let day = calendar.date(byAdding: .day, value: 1, to: now) else { return nil }
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)
        case .nextWeek:
            // Early on a Monday, 9 o'clock today is not next week.
            guard let day = calendar.date(byAdding: .day, value: 1, to: now) else { return nil }
            return calendar.nextDate(after: calendar.startOfDay(for: day), matching: DateComponents(hour: 9, minute: 0, weekday: 2),
                                     matchingPolicy: .nextTime)
        }
    }

    static func available(after now: Date = .now, calendar: Calendar = .current) -> [OCSnooze] {
        allCases.filter { $0.end(after: now, calendar: calendar) != nil }
    }

    /// Fix the deadline at the tap. A menu left open past its own time
    /// falls back to three hours.
    func action(at now: Date = .now, calendar: Calendar = .current) -> OCProposalAction {
        .snooze(until: end(after: now, calendar: calendar) ?? now.addingTimeInterval(3 * 60 * 60))
    }
}

/// A review snapshot. An Everything preview retains the destination the server
/// supplied, even when the user changes the surrounding view or grouping.
struct OCProposedTask: Identifiable, Equatable {
    enum Source: Equatable {
        case checkIn(OCProactive.Suggestion)
        case reply(messageID: String, action: OCReplyFollowUp, launch: OCTaskLaunch)
    }

    let originID: String
    let channelTitle: String
    let noticed: Date?
    let source: Source

    init(_ card: OCProactive.Suggestion, originID: String) {
        self.originID = originID
        channelTitle = card.channelTitle
        noticed = card.createdAt
        source = .checkIn(card)
    }

    init?(reply action: OCReplyFollowUp, to message: OCMessage, in channel: OCSession) {
        guard action.kind == .task, message.type == "assistant", channel.isSidebarRoot,
              channel.archivedAt == nil, channel.directory?.isEmpty == false else { return nil }
        originID = channel.id
        channelTitle = channel.sidebarTitle
        noticed = message.createdAt
        let prompt = action.deliveryID(in: channel.id, replyingTo: message.id)
        let launch = OCTaskLaunch(parentID: channel.id, text: action.request,
                                  sessionID: action.taskSessionID(in: channel.id, replyingTo: message.id), messageID: prompt)
        source = .reply(messageID: message.id, action: action, launch: launch)
    }

    var id: String {
        switch source {
        case .checkIn(let card): "brief-" + card.scopedKey
        case .reply(_, let action, let launch): "reply-\(launch.messageID)-\(action.label)"
        }
    }
    var title: String {
        switch source {
        case .checkIn(let card): card.title
        case .reply(_, let action, _): action.label
        }
    }
    var detail: String {
        switch source {
        case .checkIn(let card): card.detail
        case .reply(_, let action, _): action.label == action.request ? "" : action.request
        }
    }
    var prompt: String {
        switch source {
        case .checkIn(let card): card.editablePrompt ?? card.actionPrompt
        case .reply(_, let action, _): action.request
        }
    }
    var modelSuggested: Bool {
        switch source {
        case .checkIn(let card): card.sourceKind == "model_proposal"
        case .reply: true
        }
    }
    var evidence: String {
        if case .checkIn(let card) = source { return card.evidence }
        return ""
    }
    var steps: [String] {
        if case .checkIn(let card) = source { return card.steps }
        // A conversational offer is one request. Only display an actual plan.
        return []
    }
    /// An older plugin ignores an edited text and starts its own.
    var canEdit: Bool {
        switch source {
        case .checkIn(let card): card.editablePrompt != nil
        case .reply: true
        }
    }
    /// What a check-in sends when its safety rules come on top of the editable text.
    var fullPrompt: String? {
        guard case .checkIn(let card) = source, card.actionPrompt != prompt else { return nil }
        return card.actionPrompt
    }
    /// The most text the check-in plugin accepts.
    static let longestPrompt = 8_000
    var canSnooze: Bool {
        if case .checkIn = source { return true }
        return false
    }

    func changed(in current: OCProactive.Suggestion?) -> Bool {
        guard let current, case .checkIn(let reviewed) = source else { return false }
        return !current.canStart(from: reviewed)
    }
}

@MainActor @Observable
final class OCProposalController {
    /// The part of the screen that offered the task, which is where it opens.
    enum Place { case reply, brief, chat, suggestions }

    private struct DraftKey: Hashable {
        let scope: UUID
        let id: String
    }

    private struct SuggestionDraft {
        let card: OCProactive.Suggestion
        let text: String
    }

    private let draftScope = UUID()
    private let recoveryScope: (api: OCAPI, profile: String)?
    private(set) var selected: OCProposedTask?
    private(set) var place = Place.reply
    /// The task's instructions as the person left them.
    var text = "" {
        didSet {
            guard let selected, selected.canEdit else { return }
            let edit = text == selected.prompt ? nil : text
            if case .checkIn(let card) = selected.source {
                var drafts = suggestionDrafts(for: selected)
                drafts.removeAll { card.canStart(from: $0.card) }
                if let edit { drafts.append(SuggestionDraft(card: card, text: edit)) }
                OCUnsent.keep(drafts.isEmpty ? nil : drafts, for: draftKey(for: selected))
            } else {
                OCUnsent.keep(edit, for: draftKey(for: selected))
            }
        }
    }
    private(set) var busy = false
    private(set) var issue: String?
    private(set) var notice: String?
    private var operation = UUID()
    /// The check-in suggestion just hidden, while it can still be brought back.
    private(set) var hidden: OCProactive.Suggestion?
    private(set) var hiddenIssue: String?
    private(set) var restoring = false

    init(api: OCAPI? = nil, profile: String = "") {
        recoveryScope = api.map { ($0, profile) }
    }

    private func recovery(for proposal: OCProposedTask) -> OCReplyTaskRecovery? {
        guard let recoveryScope, case .reply(let messageID, let action, let launch) = proposal.source else { return nil }
        return OCReplyTaskRecovery(api: recoveryScope.api, profile: recoveryScope.profile, messageID: messageID,
                                   action: action, launch: launch)
    }

    func resumesStart(_ proposal: OCProposedTask) -> Bool {
        (try? recovery(for: proposal)?.pending()) != nil
    }

    private func draftKey(for proposal: OCProposedTask) -> DraftKey {
        DraftKey(scope: draftScope, id: proposal.id)
    }

    private func suggestionDrafts(for proposal: OCProposedTask) -> [SuggestionDraft] {
        OCUnsent.value(draftKey(for: proposal)) ?? []
    }

    func earlierDrafts(for proposal: OCProposedTask) -> [String] {
        guard case .checkIn(let card) = proposal.source else { return [] }
        return suggestionDrafts(for: proposal).filter { !card.canStart(from: $0.card) }.map(\.text)
    }

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The open task, when this card offered it here.
    func opened(_ card: OCProactive.Suggestion, in place: Place) -> OCProposedTask? {
        guard self.place == place, let selected, case .checkIn(let shown) = selected.source,
              shown.scopedKey == card.scopedKey else { return nil }
        return selected
    }

    func opened(replyTo messageID: String) -> OCProposedTask? {
        guard place == .reply, let selected, case .reply(messageID, _, _) = selected.source else { return nil }
        return selected
    }

    func show(_ proposal: OCProposedTask, in place: Place) {
        guard !busy else { return }
        self.place = place
        notice = nil
        issue = nil
        selected = proposal
        if case .checkIn(let card) = proposal.source {
            // A revision can keep its ID while asking for different work.
            text = suggestionDrafts(for: proposal).first { card.canStart(from: $0.card) }?.text ?? proposal.prompt
        } else {
            // An interrupted start goes on with the words it began with.
            let begun = try? recovery(for: proposal)?.pending()
            text = begun?.text ?? OCUnsent.value(draftKey(for: proposal)) ?? proposal.prompt
        }
    }

    func close() {
        operation = UUID()
        selected = nil
        issue = nil
        busy = false
        notice = nil
    }

    /// Closes the card where it was opened, unless a start is running or another card took its place.
    func close(_ proposal: OCProposedTask, in place: Place? = nil) {
        guard !busy, selected == proposal, place == nil || self.place == place else { return }
        close()
    }

    func closeInlineSuggestion(_ card: OCProactive.Suggestion) {
        guard !busy, opened(card, in: .chat) != nil else { return }
        close()
    }

    func clearNotice() { notice = nil }

    func clearDraft(for card: OCProactive.Suggestion, matching prompt: String) {
        let proposal = OCProposedTask(card, originID: card.channelID)
        let drafts = suggestionDrafts(for: proposal).filter {
            !card.canStart(from: $0.card) || $0.text.trimmingCharacters(in: .whitespacesAndNewlines) != prompt
        }
        OCUnsent.keep(drafts.isEmpty ? nil : drafts, for: draftKey(for: proposal))
    }

    func hid(_ card: OCProactive.Suggestion) {
        hidden = card
        hiddenIssue = nil
    }

    func forgetHidden(_ card: OCProactive.Suggestion) {
        guard !restoring, hidden?.scopedKey == card.scopedKey else { return }
        hidden = nil
        hiddenIssue = nil
    }

    func undoHide(_ card: OCProactive.Suggestion, in workspace: OCWorkspace) async {
        guard workspace.isOnline, !restoring, hidden?.scopedKey == card.scopedKey else { return }
        restoring = true
        hiddenIssue = nil
        defer { restoring = false }
        do {
            try await OCProactiveClient(api: workspace.api).restore(card)
            if hidden?.scopedKey == card.scopedKey { hidden = nil }
            workspace.refreshSuggestions()
        } catch {
            hiddenIssue = OCServerSelection.explain(error)
        }
    }

    func canSubmit(_ proposal: OCProposedTask, in workspace: OCWorkspace) -> Bool {
        guard selected == proposal, workspace.isOnline,
              let origin = workspace.openThread(proposal.originID), origin.session.archivedAt == nil else { return false }
        switch proposal.source {
        case .checkIn(let card):
            let parent = workspace.sessions.first { $0.id == card.channelID } ??
                workspace.taskDirectory?.channels.first { $0.id == card.channelID }
            return parent?.isSidebarRoot == true && parent?.archivedAt == nil &&
                parent?.directory == card.projectDirectory && card.status == .open
        case .reply(let messageID, let action, _):
            return origin.connected && origin.error == nil && !workspace.starts.offered(by: messageID)
                && origin.replyFollowUpsByMessage()[messageID]?.contains(action) == true
        }
    }

    func perform(_ action: OCProposalAction, proposal: OCProposedTask, in workspace: OCWorkspace,
                 onConfirmed: @escaping @MainActor () -> Void = {}) async {
        guard !busy, selected == proposal else { return }
        guard canSubmit(proposal, in: workspace) else {
            issue = workspace.isOnline ? "Go back and check the latest conversation before starting this task." : nil
            return
        }
        let request = trimmedText
        guard action != .start || !proposal.canEdit || !request.isEmpty else { return }
        if action == .start, proposal.canEdit, request.count > OCProposedTask.longestPrompt {
            issue = "Shorten this to \(OCProposedTask.longestPrompt.formatted()) characters or fewer."
            return
        }
        if action == .start { return await start(proposal, text: request, in: workspace, onConfirmed: onConfirmed) }
        let token = UUID()
        operation = token
        busy = true
        issue = nil
        defer { if operation == token { busy = false } }
        do {
            switch proposal.source {
            case .checkIn(let card):
                try await workspace.suggestions.change(card, action, workspace)
                workspace.suggestions.clearNote(for: card)
                workspace.refreshSuggestions()
            case .reply(let messageID, _, _):
                if case .snooze = action { return }
                workspace.openThread(proposal.originID)?.resolveTaskReplyOffer(messageID)
                OCUnsent.keep(nil as String?, for: draftKey(for: proposal))
            }
            guard operation == token, workspace.isOpen(proposal.originID) else { return }
            selected = nil
        } catch {
            if operation == token { issue = OCServerSelection.explain(error) }
        }
    }

    static func startsInPlace(place: Place, channelID: String, activeID: String?) -> Bool {
        (place == .chat || place == .reply) && channelID == activeID
    }

    /// In its own conversation the task's row takes the card's place at once, and says it if the start fails.
    /// From anywhere else the card stays until OpenCode has answered.
    private func start(_ proposal: OCProposedTask, text: String, in workspace: OCWorkspace,
                       onConfirmed: @escaping @MainActor () -> Void) async {
        let channel = switch proposal.source {
        case .checkIn(let card): card.channelID
        case .reply(_, _, let launch): launch.parentID
        }
        let here = Self.startsInPlace(place: place, channelID: channel, activeID: workspace.isOpen(channel) ? channel : workspace.activeID)
        let token = UUID()
        operation = token
        issue = nil
        if here { selected = nil } else { busy = true }
        defer { if operation == token { busy = false } }

        let started: Bool, task: String
        switch proposal.source {
        case .checkIn(let card):
            task = card.childSessionID
            started = await workspace.start(card, prompt: proposal.canEdit && text != proposal.prompt ? text : nil,
                                            onConfirmed: onConfirmed)
        case .reply(let messageID, let offer, let launch):
            guard let thread = workspace.openThread(launch.parentID) else { return }
            task = launch.sessionID
            let client = workspace.client, directory = thread.directory
            let edited = OCTaskLaunch(parentID: launch.parentID, text: text,
                                      sessionID: launch.sessionID, messageID: launch.messageID)
            let recovery = recovery(for: proposal)
            let wasKnown = thread.childSessions.contains { $0.id == launch.sessionID }
            started = await workspace.start(task, title: offer.label, in: launch.parentID, replyID: messageID) { [weak thread] in
                async let parentRead = client.session(launch.parentID)
                async let offerRead = client.message(launch.parentID, messageID: messageID)
                let (parent, original) = try await (parentRead, offerRead)
                guard parent.isSidebarRoot, parent.archivedAt == nil, parent.directory == directory,
                      OCReplyFollowUps.offer(in: original, requiringTask: true)?.actions.contains(offer) == true else {
                    throw OCError("This reply no longer offers the same task.")
                }
                let child: OCSession?
                do { child = try await client.session(launch.sessionID) }
                catch let error as OCError where error.status == 404 {
                    guard !wasKnown else { throw error }
                    child = nil
                }
                // If this is cut off, the next try goes on with the same task and words.
                try? recovery?.keep(edited)
                if let child {
                    try await edited.resume(child, in: client)
                } else {
                    try await edited.submit(client, titleOverride: offer.label, verifiedParent: parent)
                }
                thread?.resolveTaskReplyOffer(messageID, admittedChild: launch.sessionID)
                try? recovery?.confirm(edited.text)
            }
            if started {
                OCUnsent.keep(nil as String?, for: draftKey(for: proposal))
            }
        }
        guard !here else { return }
        let problem = workspace.starts.all.first { $0.id == task }?.problem
        if !started { workspace.starts.forget(task) }
        guard operation == token, workspace.isOpen(proposal.originID) else { return }
        if started {
            selected = nil
            notice = "Started in " + proposal.channelTitle
        } else {
            issue = problem
        }
    }
}

import Combine
import SwiftUI

/// The suggestions a conversation shows, each where it arrived. They stay there while the conversation goes on.
@MainActor @Observable
final class OCPlacedSuggestions {
    /// Why a suggestion couldn't be hidden, shown where it is.
    struct Note: Equatable {
        let channelID: String
        let arrived: Date
        let text: String
    }

    private var open: [String: [OCProactive.Suggestion]] = [:]
    /// Every project's suggestions, for the brief in the main chat.
    private(set) var brief: [OCProactive.Suggestion] = []
    private(set) var briefIncomplete = false
    private(set) var pending: Set<String> = []
    private(set) var note: Note?
    private var snoozed: [String: Date] = [:]
    @ObservationIgnored private var changeRevision: UInt64 = 0
    private let changes = PassthroughSubject<OCProactive.Suggestion, Never>()
    var confirmedChanges: AnyPublisher<OCProactive.Suggestion, Never> { changes.eraseToAnyPublisher() }

    func cards(in channel: OCSession) -> [OCProactive.Suggestion] { open[channel.id] ?? [] }

    func read(_ channel: OCSession, _ workspace: OCWorkspace) async {
        guard let directory = channel.directory, !directory.isEmpty else { return }
        let revision = changeRevision
        let result = await OCProactiveClient(api: workspace.api)
            .combinedOverview(directories: [directory], channelID: channel.id)
        guard !Task.isCancelled, revision == changeRevision else { return }
        switch result {
        case .failed: break // The last answer stays until the next read.
        case .unavailable:
            open[channel.id] = nil
            if note?.channelID == channel.id { note = nil }
        case .available(let overview):
            let cards = overview.suggestions.filter {
                $0.status == .open && $0.channelID == channel.id && $0.projectDirectory == directory
            }
            if open[channel.id] != cards { open[channel.id] = cards }
            if let note, note.channelID == channel.id, !cards.contains(where: { $0.arrived == note.arrived }) {
                self.note = nil
            }
        }
    }

    func clearNote(for card: OCProactive.Suggestion) {
        if note?.channelID == card.channelID, note?.arrived == card.arrived { note = nil }
    }

    func proposal(for card: OCProactive.Suggestion, in workspace: OCWorkspace) -> OCProposedTask? {
        guard !pending.contains(card.scopedKey),
              let origin = workspace.isOpen(card.channelID) ? card.channelID : workspace.activeID else { return nil }
        return OCProposedTask(card, originID: origin)
    }

    func readBrief(_ directories: [String], _ workspace: OCWorkspace) async {
        let revision = changeRevision
        let result = await OCProactiveClient(api: workspace.api)
            .combinedOverview(directories: directories, channelID: nil, daily: true)
        guard !Task.isCancelled, revision == changeRevision else { return }
        switch result {
        case .failed: briefIncomplete = true
        case .unavailable: brief = []; briefIncomplete = false
        case .available(let overview):
            if brief != overview.suggestions { brief = overview.suggestions }
            briefIncomplete = overview.incomplete
        }
    }

    func act(_ card: OCProactive.Suggestion, _ action: OCProposalAction, _ workspace: OCWorkspace) async {
        guard workspace.isOnline, pending.insert(card.scopedKey).inserted else { return }
        note = nil
        defer { pending.remove(card.scopedKey) }
        do {
            if action == .start {
                // The task's own row in the conversation takes the card's place and says what went wrong.
                guard await workspace.start(card) else { return }
                open[card.channelID]?.removeAll { $0.scopedKey == card.scopedKey }
            } else {
                try await change(card, action, workspace)
            }
            workspace.refreshSuggestions()
        } catch {
            note = Note(channelID: card.channelID, arrived: card.arrived, text: OCServerSelection.explain(error))
        }
    }

    func change(_ card: OCProactive.Suggestion, _ action: OCProposalAction, _ workspace: OCWorkspace) async throws {
        let until = try await OCProactiveClient(api: workspace.api).perform(action, on: card)
        // A read that began before confirmation can still contain the open card.
        changeRevision &+= 1
        open[card.channelID]?.removeAll { $0.scopedKey == card.scopedKey }
        brief.removeAll { $0.status == .open && $0.scopedKey == card.scopedKey }
        snoozed[card.scopedKey] = until
        if action == .hide { workspace.proposals.hid(card) }
        changes.send(card)
    }

    var nextSnooze: Date? { snoozed.values.min() }

    func finishSnoozes(at deadline: Date, in workspace: OCWorkspace) async {
        try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
        guard !Task.isCancelled, workspace.isOnline else { return }
        let date = max(deadline, .now)
        let remaining = snoozed.filter { $0.value > date }
        guard remaining.count != snoozed.count else { return }
        snoozed = remaining
        workspace.refreshSuggestions()
    }

    enum Place: Hashable {
        /// Before the first message there is.
        case top
        case after(String)
    }

    /// Where something that arrived then belongs. Nil when that part of the conversation isn't loaded.
    nonisolated static func place(_ arrived: Date, in messages: [OCMessage], hasEarlier: Bool) -> Place? {
        if let message = messages.last(where: { $0.createdAt.map { $0 <= arrived } ?? false }) { return .after(message.id) }
        return hasEarlier ? nil : .top
    }
}

extension OCProactive.Suggestion {
    /// Set once by the plugin. A later change to the suggestion must not move it.
    var arrived: Date { createdAt ?? updatedAt }
}

/// Reads one project's suggestions for as long as its conversation is on screen.
struct OCSuggestionReader: View {
    let workspace: OCWorkspace
    /// Nil reads every project, for the brief.
    let channel: OCSession?
    let visible: Bool
    @Environment(\.scenePhase) private var phase

    private struct Scope: Equatable {
        let channelID: String?
        let folders: [String]
        let revision: UInt64
        let day: Date
    }

    private var scope: Scope {
        let folders = channel.map { [$0.directory].compactMap { $0 } }
            ?? Set(OCDailyBrief.roots(in: workspace).compactMap(\.directory)).sorted()
        return Scope(channelID: channel?.id, folders: folders, revision: workspace.proactiveRevision,
                     day: Calendar.current.startOfDay(for: .now))
    }

    var body: some View {
        let scope = self.scope
        Color.clear.accessibilityHidden(true)
            .modifier(OCTaskRefresh(active: visible && phase == .active && workspace.isOnline, signal: scope) {
                if let channel { await workspace.suggestions.read(channel, workspace) }
                else { await workspace.suggestions.readBrief(scope.folders, workspace) }
            })
    }
}

/// The suggestions that arrived after one message, with what became of the ones just answered.
struct OCPlacedSuggestionsView: View {
    let workspace: OCWorkspace
    let cards: [OCProactive.Suggestion]
    let note: OCPlacedSuggestions.Note?
    let showsHidden: Bool
    let typing: (Bool) -> Void
    let reading: () -> Void
    let openProposal: (OCProposedTask, Animation?, () -> Void) -> Void
    let collapseProposal: (Animation?, () -> Void) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !cards.isEmpty {
                OCInlineSuggestionDeck(workspace: workspace, cards: cards, typing: typing,
                                       openProposal: openProposal, collapseProposal: collapseProposal) { card, action in
                    reading()
                    Task { await workspace.suggestions.act(card, action, workspace) }
                }
            }
            if let note {
                Label { Text(verbatim: note.text) } icon: { Image(systemName: "exclamationmark.circle") }
                    .font(.footnote).foregroundStyle(palette.warn)
            }
            if showsHidden { OCHiddenSuggestionNotice(workspace: workspace, owns: { _ in true }) }
        }
    }
}

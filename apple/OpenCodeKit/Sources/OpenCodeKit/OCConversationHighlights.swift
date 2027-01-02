import SwiftUI

extension OCTaskDirectory {
    /// An empty Everything conversation can link to current work without
    /// creating a message or spending a model request to summarize it.
    var highlights: [OCTaskRecord] {
        let current = tasks.filter { $0.channel.isSidebarChannel && $0.isOpen && $0.status != .idle }
        let waiting = current.filter { $0.status == .needsYou }
        let review = current.filter { $0.status == .done }
        let other = current.filter { $0.status != .needsYou && $0.status != .done }
        return Array((waiting + review + other).prefix(4))
    }
}

/// This is a view of current OpenCode data, never a manufactured chat turn.
/// Recheck the owner on every render, including after an archive or move.
struct OCDailyBrief: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let channel: OCSession
    let empty: Bool
    let visible: Bool
    let typing: (Bool) -> Void
    let reading: () -> Void
    let openProposal: (OCProposedTask) -> Void
    let collapseProposal: (OCProposedTask) -> Void
    @Environment(\.ocWindowRoom) private var room
    @Environment(\.duetPalette) private var palette
    /// What someone chose here. Nil leaves it to whether the brief is new.
    @State private var expanded: Bool?
    @State private var tapped = false
    /// The suggestions that were in the brief when it was last folded on this device.
    @AppStorage("unbound.brief.folded") private var folded = ""

    static func roots(in workspace: OCWorkspace) -> [OCSession] {
        workspace.sessions.filter { $0.isSidebarChannel && $0.archivedAt == nil }
    }

    /// The brief belongs where its newest suggestion arrived. Nil without one.
    static func arrived(in workspace: OCWorkspace) -> Date? {
        let roots = roots(in: workspace)
        let hidden = workspace.proposals.hidden.flatMap { card in roots.contains { $0.id == card.channelID } ? card : nil }
        return (suggestions(workspace.suggestions.brief, roots: roots) + [hidden].compactMap { $0 }).map(\.arrived).max()
    }

    static func suggestions(_ all: [OCProactive.Suggestion], roots: [OCSession]) -> [OCProactive.Suggestion] {
        let active = roots.filter { $0.isSidebarChannel && $0.archivedAt == nil }
        let candidates = all.filter { card in
            card.status == .open && active.contains { $0.id == card.channelID && $0.directory == card.projectDirectory }
        }.sorted {
            let left = $0.arrived, right = $1.arrived
            return left == right ? $0.scopedKey < $1.scopedKey : left > right
        }
        // Give each project a turn before listing a second idea from the same one.
        var seen = Set<String>()
        let first = candidates.filter { seen.insert($0.channelID).inserted }
        return Array((first + candidates.filter { !first.contains($0) }).prefix(3))
    }

    /// A brief stays open where it arrived until it is folded.
    nonisolated static func isNew(_ shown: [OCProactive.Suggestion], folded: Set<String>) -> Bool {
        shown.contains { !folded.contains($0.scopedKey) }
    }

    var body: some View {
        let roots = Self.roots(in: workspace), cards = workspace.suggestions.brief
        let suggestions = Self.suggestions(cards, roots: roots)
        let highlights = workspace.taskDirectory?.highlights ?? []
        let show = expanded ?? (empty || Self.isNew(suggestions, folded: Set(folded.split(separator: "\n").map(String.init))))
        VStack(alignment: .leading, spacing: 6) {
            if !suggestions.isEmpty || (empty && !highlights.isEmpty) {
                if !empty {
                    Button {
                        reading()
                        tapped = true
                        if show { folded = cards.map(\.scopedKey).joined(separator: "\n") }
                        expanded = show ? nil : true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "sunrise")
                            Text("Today’s brief").font(.subheadline.weight(.medium))
                            Image(systemName: show ? "chevron.up" : "chevron.down").font(.caption2)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .foregroundStyle(palette.muted).buttonStyle(.plain)
                    .accessibilityIdentifier("conversation.brief.toggle")
                }
                if show {
                    OCConversationHighlights(tasks: Array(highlights.prefix(4 - suggestions.count)),
                        suggestions: suggestions, incomplete: workspace.suggestions.briefIncomplete, workspace: workspace, typing: typing,
                        review: { card in
                            guard visible, workspace.isOpen(channel.id) else { return }
                            openProposal(OCProposedTask(card, originID: channel.id))
                        }, collapse: { proposal in
                            collapseProposal(proposal)
                        }, open: { task in
                            reading()
                            app.releaseReaderChat(in: room)
                            workspace.openTask(task, fromBoard: false)
                        })
                }
            } else if empty {
                // Say nothing is waiting only when the tasks could be read and none is open.
                let clear = workspace.isOnline && !workspace.missesDecisions
                    && workspace.taskDirectory.map { !$0.tasks.contains(where: \.isOpen) } == true
                OCPaintedEmpty(scene: clear ? .quiet : .start,
                               title: clear ? String(localized: "Nothing is waiting") : String(localized: "A fresh start"),
                               detail: String(localized: "Start a conversation in \(channel.sidebarTitle)."))
            }
            OCHiddenSuggestionNotice(workspace: workspace, owns: { card in
                roots.contains { $0.id == card.channelID && $0.directory == card.projectDirectory }
            })
        }
        .ocKeepsInView(open: show && !empty && !suggestions.isEmpty, byItself: !tapped)
        .onChange(of: suggestions.map(\.scopedKey)) { _, _ in tapped = false }
        .onChange(of: empty) { _, _ in expanded = nil }
    }
}

struct OCConversationHighlights: View {
    let tasks: [OCTaskRecord]
    let suggestions: [OCProactive.Suggestion]
    let incomplete: Bool
    let workspace: OCWorkspace
    let typing: (Bool) -> Void
    let review: (OCProactive.Suggestion) -> Void
    let collapse: (OCProposedTask) -> Void
    let open: (OCTaskRecord) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    @AppStorage(OCOwnerName.key) private var ownerName = ""

    private static func sentence(for task: OCTaskRecord) -> String {
        // A project's own chat is named like the project, which needs saying only once.
        let place = task.title == task.channel.sidebarTitle ? "" : " in \(task.channel.sidebarTitle)"
        return switch task.status {
        case .needsYou: "needs your input\(place)."
        case .done: "is ready for you to read\(place)."
        case .working: "is underway\(place)."
        case .failed: "couldn’t finish\(place)."
        case .stopped: "stopped\(place)."
        case .idle, .waiting: "is waiting\(place)."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OCPaintedBanner(scene: .morning, whole: true)
                .clipShape(.rect(topLeadingRadius: 24, topTrailingRadius: 24))
            words.padding([.horizontal, .bottom], 20)
        }
        .background(palette.assistantBubble, in: .rect(cornerRadius: 24))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.highlights")
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: OCOwnerName.greeting(ownerName, at: .now))
                    .font(.system(.title2, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if suggestions.isEmpty {
                    Text("Here’s where things stand.").foregroundStyle(palette.muted)
                } else {
                    Text(suggestions.count == 1
                        ? "Here’s a next step you might want to take today."
                        : "Here are a few next steps you might want to take today.")
                        .foregroundStyle(palette.muted)
                }
            }
            if !suggestions.isEmpty {
                ForEach(Array(suggestions.enumerated()), id: \.element.scopedKey) { index, card in
                    if let proposal = workspace.proposals.opened(card, in: .brief) {
                        OCProposalCard(workspace: workspace, proposal: proposal, typing: typing, currentSuggestion: card,
                                       collapse: { collapse(proposal) })
                            .ocProposalReveal(proposal.id)
                    } else {
                        Button { review(card) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("•").fontWeight(.bold).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: "bubble.left").font(.subheadline).accessibilityHidden(true)
                                        Text(verbatim: card.title).underline()
                                    }
                                    .foregroundStyle(palette.accentInk)
                                    if !card.detail.isEmpty {
                                        Text(verbatim: card.detail).lineLimit(size.isAccessibilitySize ? nil : 3)
                                    }
                                    Text(verbatim: card.channelTitle).font(.subheadline).foregroundStyle(palette.muted)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows what the task would do")
                        .accessibilityIdentifier("conversation.brief.suggestion.\(index)")
                    }
                }
            }
            ForEach(tasks) { task in
                Button {
                    open(task)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(Text(verbatim: task.title).fontWeight(.semibold).underline()) \(Text(verbatim: Self.sentence(for: task)))")
                        if let question = task.decision?.title, question != task.title {
                            Text(verbatim: question).foregroundStyle(palette.muted)
                                .lineLimit(size.isAccessibilitySize ? nil : 2)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("conversation.highlight." + task.id)
            }
            if incomplete {
                Text("Some project updates are still unavailable.")
                    .font(.footnote).foregroundStyle(palette.muted)
            }
        }
        .lineSpacing(2)
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

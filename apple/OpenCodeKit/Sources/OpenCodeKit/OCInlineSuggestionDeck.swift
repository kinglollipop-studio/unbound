import SwiftUI

/// Proactive suggestions stay at one place in the transcript, even while being reviewed.
struct OCInlineSuggestionDeck: View {
    let workspace: OCWorkspace
    let cards: [OCProactive.Suggestion]
    let typing: (Bool) -> Void
    let openProposal: (OCProposedTask, Animation?, () -> Void) -> Void
    let collapseProposal: (Animation?, () -> Void) -> Void
    let act: (OCProactive.Suggestion, OCProposalAction) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.ocOutOfSight) private var outOfSight
    @AccessibilityFocusState private var pageReadout: String?
    @State private var selection = OCSuggestionSelection()
    @State private var width: CGFloat = 0
    @State private var drag: CGFloat = 0
    @State private var swipeStart: SwipeStart?
    @State private var swipeArea = OCSuggestionSwipeArea()

    private struct SwipeStart: Equatable {
        let keys: [String]
        let index: Int
        let expanded: Bool
    }

    private var controller: OCProposalController { workspace.proposals }
    private var keys: [String] { cards.map(\.scopedKey) }
    private var hasMany: Bool { cards.count > 1 }
    private var opened: Int? { cards.firstIndex { controller.opened($0, in: .chat) != nil } }
    private var current: Int { opened ?? selection.index(in: keys) }
    private var canSwipe: Bool { hasMany && !voiceOver && !outOfSight && (opened == nil || !controller.busy) }
    private var spring: Animation? { reduceMotion || voiceOver ? nil : .spring(duration: 0.33, bounce: 0.16) }
    private var paging: OCSuggestionPaging { .init(index: current, count: cards.count, width: width) }

    var body: some View {
        if !cards.isEmpty {
            let index = current, expanded = opened
            OCSuggestionPages(expanded: expanded) {
                ForEach(Array(cards.enumerated()), id: \.element.scopedKey) { page, card in
                    let active = index == page
                    VStack(alignment: .leading, spacing: 6) {
                        header(page)
                        pageContent(card, expanded: expanded != nil, active: active)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background {
                        if expanded != nil { Color.clear.duetCard(cornerRadius: 22) }
                        else { Color.clear.duetChatCard() }
                    }
                    .offset(x: CGFloat(page - index) * (width + 12) + drag)
                    .opacity(active || (width > 0 && abs(page - index) <= 1) ? 1 : 0)
                    .disabled(!active)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
            .padding(3).clipped().padding(-3)
            .background {
                if hasMany && expanded == nil {
                    RoundedRectangle(cornerRadius: 20, style: .continuous).fill(palette.subtle)
                        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(palette.border.opacity(0.65), lineWidth: 0.5))
                        .padding(.horizontal, 10).offset(y: 7).accessibilityHidden(true)
                }
            }
            .padding(.bottom, hasMany && expanded == nil ? 7 : 0)
            #if os(iOS)
            .gesture(OCCardSwipe(canGoNext: canSwipe, canGoBack: canSwipe,
                                 within: expanded == nil ? nil : swipeArea, track: track))
            .ocYieldsChatSwipe { _ in canSwipe && expanded == nil }
            #else
            .gesture(OCMacSuggestionSwipe(enabled: canSwipe, within: expanded == nil ? nil : swipeArea, track: track))
            #endif
            .ocOnEscape(expanded != nil && !outOfSight && !controller.busy, physicalEscape: true) { collapse() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Suggested next step")
            .onChange(of: keys, initial: true) { _, keys in
                selection.select(current, in: keys)
                drag = 0
            }
        }
    }

    private func header(_ index: Int) -> some View {
        let label = HStack(spacing: 6) {
            Image(systemName: "lightbulb").foregroundStyle(palette.accent).accessibilityHidden(true)
            Text(cards[index].sourceKind == "model_proposal" ? "Suggested by AI" : "Suggested next step")
                .foregroundStyle(palette.muted)
        }.font(.caption.weight(.medium))
        return ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 8) {
                    label.fixedSize()
                    Spacer(minLength: 8)
                    if hasMany { pager(index) }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                label
                if hasMany { pager(index) }
            }
        }
    }

    private func pager(_ index: Int) -> some View {
        HStack(spacing: 0) {
            arrow(-1, index: index)
            Text("\(index + 1) of \(cards.count)").font(.caption).monospacedDigit().foregroundStyle(palette.muted)
                .fixedSize().accessibilityIdentifier("proactive.inline.position")
                .accessibilityFocused($pageReadout, equals: cards[index].scopedKey)
            arrow(1, index: index)
        }
    }

    private func arrow(_ direction: Int, index: Int) -> some View {
        let enabled = cards.indices.contains(index + direction) && (opened == nil || !controller.busy)
        return Button { settle(at: index + direction) } label: {
            Image(systemName: direction < 0 ? "chevron.backward" : "chevron.forward")
                .font(.caption.weight(.semibold)).foregroundStyle(enabled ? palette.ink : palette.muted.opacity(0.55))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(OCReadableButtonStyle())
        .disabled(!enabled)
        .accessibilityLabel(direction < 0 ? Text("Previous suggestion") : Text("Next suggestion"))
        .accessibilityValue(Text("\(index + 1) of \(cards.count)"))
        .accessibilityIdentifier(direction < 0 ? "proactive.inline.previous" : "proactive.inline.next")
    }

    @ViewBuilder private func pageContent(_ card: OCProactive.Suggestion, expanded: Bool, active: Bool) -> some View {
        if expanded {
            if active, let proposal = controller.opened(card, in: .chat) {
                OCProposalCard(workspace: workspace, proposal: proposal, typing: typing, currentSuggestion: card,
                               inline: .init(close: collapse, swipeArea: canSwipe ? swipeArea : nil))
                    .ocProposalReveal(proposal.id)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    OCProposalHeading(title: card.title, destination: card.channelTitle, expanded: true)
                    Text(verbatim: card.detail).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(palette.ink)
            }
        } else {
            let pending = workspace.suggestions.pending.contains(card.scopedKey)
            VStack(alignment: .leading, spacing: 6) {
                reviewBody(card).disabled(pending)
                actions(card, isPending: pending)
            }
        }
    }

    private func reviewBody(_ card: OCProactive.Suggestion) -> some View {
        let detail = card.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason = card.evidence.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit: Int? = typeSize.isAccessibilitySize ? nil : 2
        return Button { review(card) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: card.title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                if !detail.isEmpty { Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted).lineLimit(limit) }
                if !reason.isEmpty && reason != detail {
                    Text(verbatim: reason).font(.footnote).foregroundStyle(palette.muted).lineLimit(limit)
                }
            }
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows what the task would do").accessibilityIdentifier("proactive.inline.review.\(card.id)")
    }

    private func actions(_ card: OCProactive.Suggestion, isPending: Bool) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button("Hide") { act(card, .hide) }
                .buttonStyle(DuetCardButtonStyle(.outlined))
                .accessibilityHint("Hides \(card.title)")
                .accessibilityIdentifier("proactive.inline.dismiss.\(card.id)")
            Button {
                act(card, .start)
            } label: {
                if isPending {
                    ProgressView().controlSize(.small).tint(palette.primaryButtonForeground)
                } else {
                    Text("Start")
                }
            }
            .buttonStyle(DuetCardButtonStyle(.filled))
            .accessibilityLabel(isPending ? "Updating suggestion" : "Start")
            .accessibilityHint("Starts \(card.title)")
            .accessibilityIdentifier("proactive.inline.start.\(card.id)")
        }
        .disabled(isPending || !workspace.isOnline)
    }

    private func review(_ card: OCProactive.Suggestion) {
        guard !controller.busy, let proposal = workspace.suggestions.proposal(for: card, in: workspace) else { return }
        openProposal(proposal, nil) {
            workspace.suggestions.clearNote(for: card)
            controller.show(proposal, in: .chat)
        }
    }

    private func collapse() {
        guard let index = opened, !controller.busy else { return }
        collapseProposal(nil) {
            selection.select(index, in: keys)
            drag = 0
            controller.closeInlineSuggestion(cards[index])
        }
    }

    private func track(_ phase: OCSuggestionDrag) {
        let start = SwipeStart(keys: keys, index: current, expanded: opened != nil)
        switch phase {
        case .moved(let x):
            if swipeStart == nil { swipeStart = start }
            if swipeStart == start { drag = reduceMotion ? 0 : paging.travel(x) }
        case .ended(let x, let velocity):
            let sameDeck = swipeStart == start
            swipeStart = nil
            settle(at: sameDeck ? paging.destination(x: x, velocity: velocity) : current)
        case .cancelled:
            swipeStart = nil
            withAnimation(spring) { drag = 0 }
        }
    }

    private func settle(at index: Int) {
        guard cards.indices.contains(index), current != index else {
            withAnimation(spring) { drag = 0 }
            return
        }
        if opened != nil {
            let card = cards[index]
            guard !controller.busy, let proposal = workspace.suggestions.proposal(for: card, in: workspace) else {
                withAnimation(spring) { drag = 0 }
                return
            }
            openProposal(proposal, spring) {
                drag = 0
                selection.select(index, in: keys)
                workspace.suggestions.clearNote(for: card)
                controller.show(proposal, in: .chat)
            }
        } else {
            withAnimation(spring) {
                drag = 0
                selection.select(index, in: keys)
            }
        }
        if voiceOver { pageReadout = cards[index].scopedKey }
    }
}

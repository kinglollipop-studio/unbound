import SwiftUI

/// A suggested task opens where it was offered, with its instructions in view
/// before anything starts.
struct OCProposalCard: View {
    let workspace: OCWorkspace
    let proposal: OCProposedTask
    var typing: (Bool) -> Void = { _ in }
    var needsRefresh = false
    var currentSuggestion: OCProactive.Suggestion? = nil
    var onConfirmed: @MainActor () -> Void = {}
    var inline: Inline?
    /// Returns the card to its smaller state where it was opened. Nil when the card cannot fold.
    var collapse: (() -> Void)? = nil

    struct Inline {
        let close: () -> Void
        let swipeArea: OCSuggestionSwipeArea?
    }

    @Environment(\.duetPalette) private var palette
    @State private var showDetails = false
    @FocusState private var editing: Bool

    private var controller: OCProposalController { workspace.proposals }
    private var changed: Bool { proposal.changed(in: currentSuggestion) }
    var canStart: Bool { !changed && !needsRefresh && controller.canSubmit(proposal, in: workspace) }
    var issue: String? {
        if !workspace.isOnline { return "Reconnect to start this task." }
        if changed { return "This suggestion has changed. Close it to see the latest version." }
        if needsRefresh { return "Refresh suggestions to make changes." }
        if let issue = controller.issue { return issue }
        if controller.busy || canStart { return nil }
        return "This suggestion is out of date. Check the latest conversation."
    }

    @ViewBuilder var body: some View {
        if inline != nil {
            content
        } else {
            content.padding(16).frame(maxWidth: .infinity, alignment: .leading).duetCard(cornerRadius: 22)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !proposal.detail.isEmpty, proposal.detail != proposal.prompt {
                Text(verbatim: proposal.detail).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            if !proposal.steps.isEmpty { steps }
            instructions
            if showDetails { details }
            if let issue {
                Text(verbatim: issue).font(.footnote).foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("proposal.error")
            }
            buttons
        }
        .foregroundStyle(palette.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("proposal.card")
        .ocKeepsTypingInView(editing)
        .onChange(of: editing) { _, value in typing(value) }
        .onDisappear { if editing { typing(false) } }
    }

    private var collapsible: Bool { inline != nil || collapse != nil }

    private var header: some View {
        HStack(alignment: collapsible ? .center : .top, spacing: 10) {
            if collapsible {
                Button(action: close) {
                    OCProposalHeading(title: proposal.title, destination: proposal.channelTitle, expanded: true)
                }
                .buttonStyle(OCReadableButtonStyle())
                .disabled(controller.busy)
                .accessibilityLabel("Collapse \(proposal.title)")
                .accessibilityValue(Text(verbatim: proposal.channelTitle))
                .accessibilityIdentifier("proposal.close")
            } else {
                OCProposalHeading(title: proposal.title, destination: proposal.channelTitle)
            }
            Menu {
                Button(showDetails ? "Hide details" : "Details", systemImage: "text.alignleft") { showDetails.toggle() }
                if proposal.canSnooze {
                    Menu("Snooze", systemImage: "clock") {
                        ForEach(OCSnooze.available(), id: \.self) { choice in
                            Button(choice.title) { perform(choice.action()) }
                        }
                    }
                    .disabled(!canStart)
                }
                Button("Close", systemImage: "chevron.up", action: close)
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .foregroundStyle(palette.muted)
            .disabled(controller.busy)
            .accessibilityLabel("Task options").accessibilityIdentifier("proposal.more")
            .padding(.vertical, collapsible ? 0 : -10).padding(.trailing, collapsible ? 0 : -10)
        }
        .background {
            if let area = inline?.swipeArea { OCSuggestionSwipeMarker(area: area) }
        }
        #if os(iOS)
        .ocYieldsChatSwipe { _ in inline?.swipeArea != nil }
        #endif
    }

    private func close() {
        guard !controller.busy else { return }
        if let inline {
            inline.close()
        } else if let collapse {
            collapse()
        } else {
            controller.close()
        }
        editing = false
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(proposal.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: "circle.dotted").font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityHidden(true)
                    Text(verbatim: step).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("proposal.step.\(index)")
            }
        }
    }

    @ViewBuilder private var instructions: some View {
        if proposal.canEdit, workspace.isOnline, !needsRefresh, !changed, !controller.resumesStart(proposal) {
            let words = Binding(get: { controller.text }, set: {
                // A field that just lost focus must not write into the next suggestion.
                if controller.selected == proposal { controller.text = $0 }
            })
            VStack(alignment: .leading, spacing: 6) {
                TextField("What this task should do", text: words, axis: .vertical)
                    .lineLimit(1...12)
                    .ocField()
                    .focused($editing)
                    .disabled(controller.busy)
                    .accessibilityIdentifier("proposal.text")
                    .ocShiftReturn()
                    .onKeyPress(.escape) {
                        guard inline != nil, !controller.busy else { return .ignored }
                        close()
                        return .handled
                    }
                #if os(macOS)
                let hint = Text("Click the text to change it.")
                #else
                let hint = Text("Tap the text to change it.")
                #endif
                hint.font(.footnote).foregroundStyle(palette.muted)
                    .accessibilityHidden(true)
            }
        } else {
            Text(verbatim: proposal.canEdit ? controller.text : proposal.prompt).font(.callout)
                .lineLimit(showDetails ? nil : 6)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityIdentifier("proposal.text")
        }
    }

    @ViewBuilder private var details: some View {
        if !proposal.evidence.isEmpty { detail("Why", proposal.evidence) }
        if let full = proposal.fullPrompt { detail("Sent with its safety rules", full) }
        if proposal.modelSuggested { detail("Suggested by", String(localized: "AI")) }
        if let noticed = proposal.noticed {
            detail("Noticed", noticed.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
        }
        ForEach(Array(controller.earlierDrafts(for: proposal).enumerated()), id: \.offset) { _, draft in
            detail("Earlier draft", draft)
        }
    }

    private func detail(_ title: LocalizedStringKey, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
            Text(verbatim: value).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { hideButton; startButton }
            VStack(spacing: 8) { startButton; hideButton }
        }
    }

    private var hideButton: some View {
        OCCardButton("Hide", .quiet) { perform(.hide) }
            .disabled(controller.busy || !canStart)
            .accessibilityHint("Removes this suggestion")
            .accessibilityIdentifier("proposal.hide")
    }

    private var startButton: some View {
        OCCardButton("Start", .main, busy: controller.busy) { perform(.start) }
            .disabled(controller.busy || !canStart || (proposal.canEdit && controller.trimmedText.isEmpty))
            .accessibilityIdentifier("proposal.start")
    }

    private func perform(_ action: OCProposalAction) {
        guard canStart else { return }
        editing = false
        Task { await controller.perform(action, proposal: proposal, in: workspace, onConfirmed: onConfirmed) }
    }
}

/// Also used for the inert preview of the card coming in from the side.
struct OCProposalHeading: View {
    let title: String
    let destination: String
    var expanded = false

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: "checklist").foregroundStyle(palette.muted).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.headline)
                    .accessibilityAddTraits(.isHeader).accessibilityIdentifier("proposal.title")
                Text(verbatim: destination).font(.footnote).foregroundStyle(palette.muted)
                    .accessibilityIdentifier("proposal.destination")
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if expanded {
                Image(systemName: "chevron.up").font(.caption.weight(.semibold))
                    .foregroundStyle(palette.muted).accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: expanded ? 44 : nil, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Hide can be taken back for a few seconds.
struct OCHiddenSuggestionNotice: View {
    let workspace: OCWorkspace
    let owns: (OCProactive.Suggestion) -> Bool

    @Environment(\.duetPalette) private var palette

    var body: some View {
        if let card = workspace.proposals.hidden, owns(card) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Label("Suggestion hidden", systemImage: "eye.slash")
                        .font(.footnote).foregroundStyle(palette.muted)
                    Spacer(minLength: 8)
                    Button("Undo") { Task { await workspace.proposals.undoHide(card, in: workspace) } }
                        .buttonStyle(.plain).font(.footnote.weight(.semibold)).foregroundStyle(palette.accentInk)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        .disabled(workspace.proposals.restoring || !workspace.isOnline)
                        .accessibilityIdentifier("proposal.undo")
                }
                if let issue = workspace.proposals.hiddenIssue {
                    Text(verbatim: issue).font(.footnote).foregroundStyle(palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .task(id: card.scopedKey) {
                try? await Task.sleep(for: .seconds(10))
                if !Task.isCancelled { workspace.proposals.forgetHidden(card) }
            }
        }
    }
}

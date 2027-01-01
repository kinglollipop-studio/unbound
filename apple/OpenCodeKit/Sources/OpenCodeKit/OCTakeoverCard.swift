import SwiftUI

/// A conversation needs the owner for a step on the server's screen, such as signing in. It waits below its last words.
struct OCTakeoverCard: View {
    let ask: OCTakeoverAsk
    let workspace: OCWorkspace

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var submission = OCDecisionSubmission<Bool>()
    @State private var pictureFailed = false
    /// The owner declined here, so the card goes away before the server's list catches up.
    @State private var declined = false

    private var directory: String? { workspace.serverScreens?.directory }

    @ViewBuilder var body: some View {
        if !declined { card } else { EmptyView() }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 12) {
                if !typeSize.isAccessibilitySize { picture }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: ask.title).font(.headline).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("takeover.title")
                    Text(ask.screen == .chrome ? "In Chrome on the server" : "On the server’s desktop")
                        .font(.subheadline).foregroundStyle(palette.muted)
                }
            }
            if !ask.reason.isEmpty { Text(verbatim: ask.reason).font(.callout) }
            if let error = submission.error {
                Text(verbatim: error).font(.footnote).foregroundStyle(palette.warn).accessibilityIdentifier("takeover.error")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { declineButton; openButton }
                VStack(spacing: 8) { openButton; declineButton }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.ink)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 22)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("takeover.card")
        .onDisappear { submission.invalidate() }
    }

    private var picture: some View {
        ZStack {
            palette.subtle
            // While the owner has the screen, the large picture is enough.
            if !pictureFailed, workspace.watch.turn == nil, let directory {
                OCServerChromeWatch(api: workspace.api, directory: directory, screen: ask.screen) { pictureFailed = true }
            } else {
                Image(systemName: ask.screen == .chrome ? "globe" : "desktopcomputer").foregroundStyle(palette.muted)
            }
        }
        .frame(width: 92, height: 58)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.border, lineWidth: 1) }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var openButton: some View {
        OCCardButton("Take over", .main) {
            if let directory { workspace.watch.takeOver(ask.screen, in: directory, ask: ask) }
        }
        .disabled(submission.isBusy || directory == nil)
        .accessibilityIdentifier("takeover.open")
    }

    private var declineButton: some View {
        OCCardButton("Not now", .quiet, busy: submission.isBusy) {
            guard let client = workspace.serverScreens else { return }
            submission.start(false) { try await client.answer(ask, done: false) } onSuccess: {
                declined = true
                Task { await workspace.refreshTakeovers() }
            }
        }
        .disabled(submission.isBusy || directory == nil)
        .accessibilityIdentifier("takeover.decline")
    }
}

import SwiftUI

extension EnvironmentValues {
    @Entry var ocPullRequests: OCPullRequests?
    /// This part of the window stays ready behind something else, so nobody can see it.
    @Entry var ocOutOfSight = false
}

extension OCPullStatus {
    var title: String {
        switch self {
        case .draft: String(localized: "Draft")
        case .open: String(localized: "Open")
        case .merged: String(localized: "Merged")
        case .closed: String(localized: "Closed")
        case .running: String(localized: "Checks running")
        case .failed: String(localized: "Checks failed")
        }
    }

    var symbol: String {
        switch self {
        case .draft, .open: "arrow.triangle.pull"
        case .merged: "arrow.triangle.merge"
        case .closed: "xmark"
        case .running: "circle.dotted"
        case .failed: "xmark.circle"
        }
    }

    func tint(_ palette: DuetPalette) -> Color {
        switch self {
        case .draft: palette.muted
        case .open: palette.ok
        case .merged: palette.channelTint("purple")
        case .running: palette.warn
        case .closed, .failed: Color(duetHex: palette.nightInk ? 0xFF8F84 : 0xB3261E)
        }
    }
}

/// Words of a reply. A pull request in them stays a quiet link, with its status beside it.
struct OCReplyWords: View {
    let words: AttributedString
    /// More words can still arrive, so an address may not be complete.
    var growing = false
    @Environment(\.ocPullRequests) private var pulls
    @Environment(\.ocCrossing) private var crossing
    @Environment(\.duetPalette) private var palette

    var body: some View {
        #if os(macOS)
        // Selectable text is laid out a second time, also with every frame of new words fading in.
        // What is still being written can be selected as soon as the next part begins.
        if growing || crossing != nil { shown.textSelection(.disabled) } else { shown }
        #else
        shown
        #endif
    }

    @ViewBuilder private var shown: some View {
        let pieces = OCPullRequest.pieces(words)
        if pieces.isEmpty, let crossing, let parts = crossing.parts(of: words) {
            OCCrossingWords(parts: parts).id(crossing.id)
        } else if pieces.isEmpty {
            Text(words)
        } else {
            line(pieces).ocWatches(growing ? [] : pieces.compactMap { if case .link(let request, _) = $0 { request } else { nil } })
        }
    }

    private func line(_ pieces: [OCPullRequest.Piece]) -> Text {
        var seen = Set<OCPullRequest>()
        return pieces.reduce(Text(verbatim: "")) { line, piece in
            switch piece {
            case .words(let words): return Text("\(line)\(Text(words))")
            case .link(let request, let label):
                let first = seen.insert(request).inserted
                return Text("\(line)\(first ? marked(request, label) : Text(quiet(label)))")
            }
        }
    }

    private func marked(_ request: OCPullRequest, _ label: AttributedString) -> Text {
        let status = pulls?.statuses[request.id]
        let tint = status?.tint(palette) ?? palette.muted
        let icon = Text(Image(systemName: status?.symbol ?? "arrow.triangle.pull")).font(.footnote)
            .foregroundColor(tint).accessibilityLabel(Text("Pull request"))
        // These spaces keep the icon, the link and its status on one line.
        let space = Text(verbatim: "\u{A0}").customAttribute(OCAddedWords())
        let link = Text("\(icon.customAttribute(OCAddedWords()))\(space)\(Text(quiet(label)))")
        guard let status else { return link }
        var word = AttributedString(status.title.replacingOccurrences(of: " ", with: "\u{A0}"))
        word.swiftUI.font = .footnote
        word.swiftUI.foregroundColor = tint
        word.link = label.link
        return Text("\(link)\(space)\(Text(word).customAttribute(OCAddedWords()))")
    }

    private func quiet(_ label: AttributedString) -> AttributedString {
        var label = label
        // Letters that are still fading in have a color of their own.
        for run in label.runs where run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] == nil {
            label[run.range].swiftUI.foregroundColor = palette.ink
        }
        label.swiftUI.underlineStyle = Text.LineStyle(pattern: .solid, color: palette.muted.opacity(0.4))
        return label
    }
}

private struct OCWatchesPullRequests: ViewModifier {
    private struct Watch: Equatable {
        let requests: [OCPullRequest]
        let seen: Bool
    }
    let requests: [OCPullRequest]
    @Environment(\.ocPullRequests) private var pulls
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocOutOfSight) private var outOfSight
    @State private var onScreen = false

    func body(content: Content) -> some View {
        // A conversation keeps all its rows, also those far above and those behind a task.
        let seen = onScreen && !outOfSight && phase == .active
        content
            .onScrollVisibilityChange(threshold: 0.01) { onScreen = $0 }
            .task(id: Watch(requests: requests, seen: seen)) {
                guard seen, !requests.isEmpty else { return }
                await pulls?.watch(requests)
            }
    }
}

extension View {
    /// Keeps the status of these pull requests current while this is on screen.
    func ocWatches(_ requests: [OCPullRequest]) -> some View { modifier(OCWatchesPullRequests(requests: requests)) }
}

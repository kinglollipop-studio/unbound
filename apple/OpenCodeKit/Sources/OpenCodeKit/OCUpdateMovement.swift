import SwiftUI

/// An update that arrived while its message was being looked at, for the second it takes to move in.
struct OCUpdateMovement: Equatable {
    let id = UUID()
    /// What the message said of itself until now.
    let before: [OCMessageUpdate]
    /// The new state makes room for itself. Out of sight above the reader it is simply there.
    let opens: Bool

    static let duration = 1.2

    /// How far the line is through the old words.
    static func line(_ time: Double) -> Double {
        part(time, from: 0.15, for: 0.55, UnitCurve.bezier(startControlPoint: .init(x: 0.5, y: 0), endControlPoint: .init(x: 0.2, y: 1)))
    }

    /// How far the new state is open.
    static func opening(_ time: Double) -> Double {
        part(time, from: 0.5, for: 0.42, UnitCurve.bezier(startControlPoint: .init(x: 0.2, y: 0.8), endControlPoint: .init(x: 0.2, y: 1)))
    }

    /// The size of its check mark, which grows a little too big first.
    static func check(_ time: Double) -> Double {
        let first = part(time, from: 0.75, for: 0.28, .easeOut)
        return first < 1 ? first * 1.15 : 1 + 0.15 * (1 - part(time, from: 1.03, for: 0.12, .easeInOut))
    }

    /// How much of a word that came in shows.
    static func word(_ time: Double) -> Double { part(time, from: 0.6, for: 0.4, .easeOut) }

    private static func part(_ time: Double, from start: Double, for length: Double, _ curve: UnitCurve) -> Double {
        time <= start ? 0 : time >= start + length ? 1 : curve.value(at: (time - start) / length)
    }
}

/// The words of a message that an update crosses out or puts in.
struct OCCrossing: Equatable {
    enum Part: Equatable {
        case kept(AttributedString), crossed(AttributedString), added(AttributedString)
    }

    let id: UUID
    let crossed: Set<String>
    let added: Set<String>

    /// Only what this update changed. What earlier ones crossed out stays as it is.
    init?(_ id: UUID, from before: OCUpdatedText?, to now: OCUpdatedText) {
        func shown(_ words: Set<String>, except others: Set<String>?) -> Set<String> {
            Set(words.subtracting(others ?? []).map { String(OCTranscriptBlock.styled($0).characters) })
        }
        self.id = id
        crossed = shown(now.crossed, except: before?.crossed)
        added = shown(now.added, except: before?.added)
        if crossed.isEmpty && added.isEmpty { return nil }
    }

    /// Nothing when these words don't change.
    func parts(of words: AttributedString) -> [Part]? {
        var spans: [(range: Range<AttributedString.Index>, crossed: Bool)] = []
        for run in words.runs {
            let isCrossed = run.inlinePresentationIntent?.contains(.strikethrough) == true
            // Bold or linked words in between don't end what is crossed out.
            if let last = spans.last, last.crossed == isCrossed {
                spans[spans.count - 1].range = last.range.lowerBound..<run.range.upperBound
            } else {
                spans.append((run.range, isCrossed))
            }
        }
        var parts: [Part] = [], changes = false
        for (index, span) in spans.enumerated() {
            let piece = words[span.range]
            if span.crossed {
                let fresh = crossed.contains(String(piece.characters))
                changes = changes || fresh
                parts.append(fresh ? .crossed(AttributedString(piece)) : .kept(AttributedString(piece)))
                continue
            }
            // A new word stands right behind the one it replaces.
            let text = String(piece.characters)
            if index > 0, let word = added.filter({ text.hasPrefix(" " + $0) }).max(by: { $0.count < $1.count }) {
                let start = words.characters.index(after: span.range.lowerBound)
                let end = words.characters.index(start, offsetBy: word.count)
                parts.append(.kept(AttributedString(words[span.range.lowerBound..<start])))
                parts.append(.added(AttributedString(words[start..<end])))
                if end < span.range.upperBound { parts.append(.kept(AttributedString(words[end..<span.range.upperBound]))) }
                changes = true
            } else {
                parts.append(.kept(AttributedString(piece)))
            }
        }
        return changes ? parts : nil
    }
}

extension EnvironmentValues {
    @Entry var ocUpdateMovement: OCUpdateMovement?
    @Entry var ocCrossing: OCCrossing?
}

/// Runs once from the moment it appears.
struct OCUpdateClock<Content: View>: View {
    @ViewBuilder let content: (Double) -> Content
    @State private var time = 0.0

    var body: some View {
        OCUpdateTime(time: time, content: content)
            .onAppear { withAnimation(.linear(duration: OCUpdateMovement.duration)) { time = OCUpdateMovement.duration } }
    }
}

private struct OCUpdateTime<Content: View>: View, @MainActor Animatable {
    var time: Double
    let content: (Double) -> Content

    var animatableData: Double {
        get { time }
        set { time = newValue }
    }

    var body: some View { content(time) }
}

private struct OCCrossedWords: TextAttribute {}
private struct OCNewWords: TextAttribute {}

/// The line goes through the old words from the left, on each of their lines at once. The words behind it step back.
struct OCCrossingWords: View {
    let parts: [OCCrossing.Part]

    var body: some View {
        let after = text(crossedOut: true), before = text(crossedOut: false)
        OCUpdateClock { time in
            // Both are laid out the same way, so the letters don't move.
            ZStack(alignment: .topLeading) {
                after.textRenderer(OCCrossingRenderer(line: OCUpdateMovement.line(time), word: OCUpdateMovement.word(time), old: false))
                before.textRenderer(OCCrossingRenderer(line: OCUpdateMovement.line(time), word: 0, old: true))
                    .accessibilityHidden(true)
            }
        }
    }

    private func text(crossedOut: Bool) -> Text {
        parts.reduce(Text(verbatim: "")) { line, part in
            switch part {
            case .kept(let words): return Text("\(line)\(Text(words))")
            case .added(let words): return Text("\(line)\(Text(words).customAttribute(OCNewWords()))")
            case .crossed(var words):
                if !crossedOut {
                    for run in words.runs {
                        words[run.range].inlinePresentationIntent?.remove(.strikethrough)
                        words[run.range].swiftUI.foregroundColor = nil
                    }
                }
                return Text("\(line)\(Text(words).customAttribute(OCCrossedWords()))")
            }
        }
    }
}

private struct OCCrossingRenderer: TextRenderer {
    let line: Double
    let word: Double
    /// Draws only the old words the line hasn't reached yet.
    let old: Bool

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for row in layout {
            let crossed = row.filter { $0[OCCrossedWords.self] != nil }.map(\.typographicBounds.rect)
            let left = crossed.map(\.minX).min() ?? 0, right = crossed.map(\.maxX).max() ?? 0
            let edge = left + (right - left) * line
            for run in row {
                if run[OCCrossedWords.self] != nil {
                    var part = context
                    let far: CGFloat = 10_000
                    part.clip(to: Path(CGRect(x: old ? edge : edge - far, y: -far, width: far, height: 2 * far)))
                    part.draw(run)
                } else if old {
                    continue
                } else if run[OCNewWords.self] != nil {
                    var part = context
                    part.opacity = word
                    part.draw(run)
                } else {
                    context.draw(run)
                }
            }
        }
    }
}

/// Gives its content a share of its height.
struct OCOpeningLayout: Layout {
    let share: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let size = subviews.first?.sizeThatFits(.init(width: proposal.width, height: nil)) else { return .zero }
        return .init(width: size.width, height: size.height * share)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(width: bounds.width, height: nil))
    }
}

import SwiftUI

struct OCUnreadDivider: View {
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func boundary(session: OCSession, messages: [OCMessage], shown: Set<String>? = nil,
                                     hasEarlier: Bool = false, gaps: Set<String> = [], quietTurns: OCQuietTurns? = nil) -> String? {
        guard session.hasNewReply,
              let viewed = session.raw["time"]["viewed"].int,
              viewed > 0 else { return nil }
        // Root replies use their delivery time, not when the assistant started writing.
        if session.parentID == nil {
            return OCNewReply.delivered(in: messages, marked: session.newsAt, hasEarlier: hasEarlier, gaps: gaps, quietTurns: quietTurns)
                .first { $0.at > viewed && shown?.contains($0.id) != false }?.id
        }
        let news = Set(OCNewReply.news(in: messages, marked: session.newsAt, hasEarlier: hasEarlier, gaps: gaps, quietTurns: quietTurns))
        return messages.first {
            shown?.contains($0.id) != false && news.contains($0.id) && ($0.raw["time"]["created"].int ?? 0) > viewed
        }?.id
    }

    /// Whether the owner has seen everything since coming back, so no line is due. The message that was last when they
    /// left still waits for its reply. One that is being written as they look isn't news; one that is done already is.
    nonisolated static func ends(with last: OCMessage, leftAfter: String?, awaited: inout Bool) -> Bool {
        if last.type == "user" {
            awaited = last.id == leftAfter
            return !awaited
        }
        return awaited && last.type == "assistant" && last.raw["time"]["completed"] == .null
    }

    var body: some View {
        HStack(spacing: 8) {
            wave(mirrored: false)
            Text("New")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.accentInk)
                .lineLimit(1)
                .layoutPriority(1)
            wave(mirrored: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("New messages")
        .accessibilityIdentifier("conversation.unread")
    }

    private func wave(mirrored: Bool) -> some View {
        let stroke = palette.accent.opacity(contrast == .increased ? 0.9 : 0.6)
        return Canvas { context, size in
            let inset: CGFloat = 1
            let span = size.width - inset * 2
            guard span > 2 else { return }
            let steps = max(1, Int((span / 13).rounded())) * 2
            let stepWidth = span / CGFloat(steps)
            let midY = size.height / 2
            var path = Path()
            path.move(to: CGPoint(x: inset, y: midY))
            for step in 0..<steps {
                let x0 = inset + CGFloat(step) * stepWidth
                let x1 = x0 + stepWidth
                let sign: CGFloat = (step.isMultiple(of: 2) ? -1 : 1) * (mirrored ? -1 : 1)
                path.addQuadCurve(
                    to: CGPoint(x: x1, y: midY),
                    control: CGPoint(x: (x0 + x1) / 2, y: midY + sign * 3)
                )
            }
            context.stroke(
                path,
                with: .color(stroke),
                style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

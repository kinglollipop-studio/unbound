import SwiftUI

enum OCChatEditingLayout {
    static func usesCompactChrome(phone: Bool, compactHeight: Bool, focused: Bool, room: CGFloat) -> Bool {
        // A hardware keyboard doesn't eat into the landscape safe area.
        phone && compactHeight && focused && room < 260
    }
}

extension EnvironmentValues {
    @Entry var ocCompactChatEditing = false
}

/// Places the + button, the message and the buttons after it, in that order.
/// Longer text usually takes the full width, with the buttons in a row below.
/// While editing in a short, wide chat, the buttons can sit beside a multiline draft.
/// It stays one layout, so the field keeps its keyboard and dictation while the text grows.
struct OCComposerLayout: Layout {
    /// The largest text sizes always need the whole width.
    var alwaysStacked = false
    var compactEditing = false
    var spacing: CGFloat = 2
    var inset: CGFloat = 10

    /// The field keeps a 44-point target, and a second line always makes it taller than that.
    static func isLong(_ height: CGFloat) -> Bool { height > 44.5 }

    /// How many lines the message shows before it scrolls. `room` is the height left for the text itself.
    /// A low screen keeps some of the conversation in view, and the buttons always stay above the keyboard.
    static func lines(room: CGFloat, line: CGFloat) -> Int {
        let fit = Int(max(0, room) / max(1, line))
        // Never one: that would move a long message back beside the buttons, which changes the room again.
        return fit >= 8 ? 8 : min(5, max(2, fit))
    }

    /// How tall the quote and attachments above the message may be before they scroll, or nil when all of it fits.
    /// `room` is the height left for them and the message, which always keeps two lines.
    static func extrasLimit(room: CGFloat, content: CGFloat, line: CGFloat, least: CGFloat = 60) -> CGFloat? {
        let most = max(least, (room - line * 2).rounded(.down))
        return content > most ? most : nil
    }

    private struct Plan {
        var add: CGSize, field: CGSize, controls: CGSize
        var fieldWidth: CGFloat
        var stacked: Bool
        var row: CGFloat { max(add.height, controls.height) }
        var height: CGFloat { stacked ? field.height + row : max(field.height, row) }
    }

    private func plan(_ width: CGFloat, _ subviews: Subviews) -> Plan {
        let add = subviews[0].sizeThatFits(.unspecified)
        let controls = subviews[2].sizeThatFits(.unspecified)
        let beside = max(0, width - add.width - controls.width - spacing * 2)
        let full = max(0, width - inset * 2)
        let inline = subviews[1].sizeThatFits(.init(width: beside, height: nil))
        // Reserve most of the usual field width. Use widths, not the fitted line count:
        // moving the buttons changes the height available to those lines.
        let wideEnough = full > 0 && beside >= full * 0.75
        if !alwaysStacked, (compactEditing && wideEnough) || !Self.isLong(inline.height) {
            return Plan(add: add, field: inline, controls: controls, fieldWidth: beside, stacked: false)
        }
        let long = subviews[1].sizeThatFits(.init(width: full, height: nil))
        return Plan(add: add, field: long, controls: controls, fieldWidth: full, stacked: true)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(spacing * 2, +)
        let width = if let offered = proposal.width, offered.isFinite { offered } else { ideal }
        return CGSize(width: width, height: plan(width, subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let plan = plan(bounds.width, subviews)
        let bottom = bounds.maxY
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bottom), anchor: .bottomLeading, proposal: .init(plan.add))
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: bottom), anchor: .bottomTrailing, proposal: .init(plan.controls))
        let field = ProposedViewSize(width: plan.fieldWidth, height: plan.field.height)
        if plan.stacked {
            subviews[1].place(at: CGPoint(x: bounds.minX + inset, y: bounds.minY), anchor: .topLeading, proposal: field)
        } else {
            subviews[1].place(at: CGPoint(x: bounds.minX + plan.add.width + spacing, y: bottom),
                              anchor: .bottomLeading, proposal: field)
        }
    }
}

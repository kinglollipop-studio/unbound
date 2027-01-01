import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor @Suite struct OCComposerLayoutTests {
    /// Stands in for the message field: `text` points of words, wrapped into 20-point lines.
    private struct Words: Layout {
        let text: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let width = max(1, proposal.width ?? text)
            return CGSize(width: width, height: max(44, (text / width).rounded(.up) * 20 + 14))
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {}
    }

    private func height(words: CGFloat, large: Bool = false, compact: Bool = false,
                        width: CGFloat = 340, controls: CGFloat = 92) -> CGFloat? {
        let box = OCComposerLayout(alwaysStacked: large, compactEditing: compact) {
            Color.clear.frame(width: 44, height: 44)
            Words(text: words) { Color.clear }
            Color.clear.frame(width: controls, height: 44)
        }
        .frame(width: width)
        let renderer = ImageRenderer(content: box)
        renderer.scale = 1
        return renderer.cgImage.map { CGFloat($0.height) }
    }

    @Test func oneLineSharesTheRowWithTheButtons() {
        // 340 - 44 - 92 - 4 leaves 200 beside the buttons.
        #expect(height(words: 200) == 44)
    }

    @Test func longerTextGetsTheFullWidthAboveTheButtons() {
        // 201 needs two lines beside the buttons, but only one of 320 above them.
        #expect(height(words: 201) == 88)
        // 960 is three full lines. Beside the buttons it would be five.
        #expect(height(words: 960) == 118)
    }

    @Test func compactEditingKeepsBothWrappedLinesAndGivesTheButtonRowBackToTheChat() {
        // 700 points leaves 560 beside the buttons: 920 wraps to two lines in either layout.
        #expect(height(words: 920, width: 700) == 98)
        #expect(height(words: 920, compact: true, width: 700) == 54)
    }

    @Test func compactEditingCanWrapAnExtraLineAndStillLeaveMoreRoomForTheChat() {
        // Three lines beside the buttons are still shorter than two lines plus the button row.
        #expect(height(words: 1_180, compact: true, width: 700) == 74)
    }

    @Test func compactEditingFitsTheWiderControlGroupWhenThereIsRoom() {
        #expect(height(words: 1_180, compact: true, width: 720, controls: 140) == 74)
    }

    @Test func compactEditingStacksWhenAnExtraControlWouldSqueezeTheDraft() {
        // At this width two trailing controls leave 530 of 650 points for text.
        // Adding another drops that to 482, below three quarters of the full width.
        #expect(height(words: 920, compact: true, width: 670, controls: 92) == 54)
        #expect(height(words: 920, compact: true, width: 670, controls: 140) == 98)
    }

    @Test func compactEditingDoesNotTradeAReasonableFieldWidthForTheControls() {
        // Three trailing controls (dictation, live voice and send) leave only 82 points for text.
        #expect(height(words: 166, compact: true, width: 270, controls: 140) == 88)
    }

    @Test func compactEditingLeavesAnEmptyFieldInTheExistingRow() {
        #expect(height(words: 0, compact: true, width: 270, controls: 140) == 44)
    }

    @Test func compactEditingKeepsLongDraftsStackedInANarrowPane() {
        // Beside the controls this needs seven lines (154 points), rather than four plus the controls (138).
        #expect(height(words: 1_205, compact: true) == 138)
    }

    @Test func compactEditingKeepsTheFullWidthAtAccessibilitySizes() {
        #expect(height(words: 920, large: true, compact: true, width: 700) == 98)
    }

    @Test func aLowScreenShowsFewerLines() {
        #expect(OCComposerLayout.lines(room: 400, line: 22) == 8)
        #expect(OCComposerLayout.lines(room: 176, line: 22) == 8)
        // Seven would fit, but the conversation keeps some of the room.
        #expect(OCComposerLayout.lines(room: 150, line: 22) == 5)
        #expect(OCComposerLayout.lines(room: 90, line: 22) == 4)
        #expect(OCComposerLayout.lines(room: -20, line: 22) == 2)
    }

    @Test func compactChatSpacingNeedsAFocusedPhoneWithLittleHeight() {
        #expect(OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: true, focused: true, room: 166))
        #expect(OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: true, focused: true, room: 210))
        #expect(OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: true, focused: true, room: 259))
        #expect(!OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: true, focused: true, room: 260))
        #expect(!OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: true, focused: true, room: 369))
        #expect(!OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: false, focused: true, room: 210))
        #expect(!OCChatEditingLayout.usesCompactChrome(phone: true, compactHeight: true, focused: false, room: 210))
        #expect(!OCChatEditingLayout.usesCompactChrome(phone: false, compactHeight: true, focused: true, room: 210))
    }

    @Test func aQuoteAndAttachmentsScrollOnlyWhenTheMessageWouldLoseItsLines() {
        #expect(OCComposerLayout.extrasLimit(room: 400, content: 180, line: 22) == nil)
        #expect(OCComposerLayout.extrasLimit(room: 224, content: 180, line: 22) == nil)
        #expect(OCComposerLayout.extrasLimit(room: 223, content: 180, line: 22) == 179)
        // Always enough left to see that something is there.
        #expect(OCComposerLayout.extrasLimit(room: 80, content: 180, line: 53) == 60)
        #expect(OCComposerLayout.extrasLimit(room: -20, content: 0, line: 22) == nil)
        // A row of pictures stays whole.
        #expect(OCComposerLayout.extrasLimit(room: 80, content: 180, line: 53, least: 72) == 72)
        #expect(OCComposerLayout.extrasLimit(room: 80, content: 72, line: 53, least: 72) == nil)
    }

    @Test func onlyAClearSwipeDownClosesTheKeyboard() {
        #expect(OCKeyboardSwipe.closes(CGSize(width: 10, height: 60)))
        #expect(!OCKeyboardSwipe.closes(CGSize(width: 0, height: 40)))
        #expect(!OCKeyboardSwipe.closes(CGSize(width: -70, height: 60)))
        #expect(!OCKeyboardSwipe.closes(CGSize(width: 0, height: -80)))
    }

    @Test func largestTextAlwaysPutsTheButtonsBelow() {
        #expect(height(words: 100, large: true) == 88)
    }
}

import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCPressedWordsTests {
    fileprivate static let code = OCPlatformFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    private func word(_ text: String, part: IndexPath, paragraph: Int = 0, offset: Int, verbatim: Bool = false) -> String? {
        let styled = OCMessageSelectionText.styled(text, verbatim: verbatim, ink: .black, codeFont: Self.code)
        return OCMessageSelectionText.word(at: .init(part: part, paragraph: paragraph, offset: offset), in: styled)
            .map { (styled.string as NSString).substring(with: $0) }
    }

    /// Without a fresh touch, a menu anchors to the part of the bubble that is on screen.
    @Test func aMenuWithoutAFreshTouchAnchorsToTheVisiblePart() throws {
        let frame = CGRect(x: 20, y: -1000, width: 500, height: 3000)
        let window = CGRect(x: 0, y: 0, width: 800, height: 600)
        let anchor = try #require(OCPress.visibleAnchor(of: frame, in: window))
        #expect(abs(anchor.x - 0.5) < 0.001)
        #expect(abs(anchor.y - 1300.0 / 3000.0) < 0.001)
        #expect(OCPress.visibleAnchor(of: CGRect(x: 0, y: 700, width: 100, height: 100), in: window) == nil)
    }

    /// A rotation, fold or resize after the press must not move the popover off the finger.
    @Test func aPressKeepsItsPlaceWhenTheBubbleResizes() throws {
        let press = OCPress()
        press.measure(CGSize(width: 300, height: 600), in: "reply")
        press.began("reply", at: CGPoint(x: 75, y: 150), height: 0)
        press.measure(CGSize(width: 600, height: 1200), in: "reply")
        let anchor = try #require(press.anchor(in: "reply"))
        #expect(abs(anchor.x - 0.25) < 0.001)
        #expect(abs(anchor.y - 0.25) < 0.001)
    }

    @Test func anOldTouchCannotAnchorANewMenu() {
        let press = OCPress()
        press.measure(CGSize(width: 300, height: 600), in: "reply")
        press.began("reply", at: CGPoint(x: 75, y: 150), height: 0)
        #expect(press.anchor(in: "reply", now: .now.advanced(by: .seconds(3))) == nil)
        #expect(press.anchor(in: "another message") == nil)
    }

    @Test func aPlaceIsCountedInItsOwnBlock() {
        let reply = "# Notes\nRun **this** now.\n- One\n  - Two parts\n```sh\nls -l\n  pwd\n```\n> Said once"
        #expect(word(reply, part: [0, 0], offset: 2) == "Notes")
        #expect(word(reply, part: [1, 0], offset: 5) == "this")
        #expect(word(reply, part: [3, 0], offset: 4) == "parts")
        #expect(word(reply, part: [4, 0], paragraph: 1, offset: 3) == "pwd")
        #expect(word(reply, part: [5, 0], offset: 9) == "once")
        #expect(word(reply, part: [9, 0], offset: 0) == nil)
    }

    @Test func aTablePlaceIsInItsCell() {
        let table = "| Name | Cost |\n|---|---|\n| One thing | $1 |\n|  | Later on |"
        #expect(word(table, part: [0, 1], offset: 0) == "Cost")
        #expect(word(table, part: [0, 2], offset: 5) == "thing")
        #expect(word(table, part: [0, 5], offset: 7) == "on")
        #expect(word(table, part: [0, 4], offset: 0) == nil)
    }

    @Test func aPlaceBetweenWordsTakesTheNearestOne() {
        #expect(word("One   two", part: [0, 0], offset: 3, verbatim: true) == "One")
        #expect(word("One   two", part: [0, 0], offset: 5, verbatim: true) == "two")
        #expect(word("Done.", part: [0, 0], offset: 40, verbatim: true) == "Done")
        #expect(word("👩‍👩‍👧 family", part: [0, 0], offset: 9, verbatim: true) == "family")
        #expect(word("→ →", part: [0, 0], offset: 2, verbatim: true) == "→")
    }

    #if os(macOS)
    /// A message as the conversation draws it, and the word under any point of it.
    @MainActor private final class Drawn {
        private let text: String
        private let verbatim: Bool
        private let host: NSHostingView<AnyView>
        private let window: NSWindow
        private var place: OCPressedPlace?

        init(_ text: String, verbatim: Bool = false) {
            self.text = text
            self.verbatim = verbatim
            host = NSHostingView(rootView: AnyView(EmptyView()))
            window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 900), styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            // A table measures its room before it settles.
            for _ in 0..<10 { show(.zero) }
        }

        private func show(_ point: CGPoint, scrolled: [Int: CGFloat] = [:]) {
            host.rootView = AnyView(OCMessageText(text: text, verbatim: verbatim, key: "test", finding: true)
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true).frame(width: 320, alignment: .leading)
                .ocPressedPlace(at: point, text: text, verbatim: verbatim, scrolled: scrolled) { [weak self] in self?.place = $0 }
                .hidden())
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.004))
        }

        func word(at point: CGPoint, scrolled: [Int: CGFloat] = [:]) async throws -> String {
            // Hundreds of points in a row hold the main actor for seconds, and tests that wait on it time out.
            await Task.yield()
            show(point, scrolled: scrolled)
            let styled = OCMessageSelectionText.styled(text, verbatim: verbatim, ink: .black, codeFont: OCPressedWordsTests.code)
            let place = try #require(place)
            let range = try #require(OCMessageSelectionText.word(at: place, in: styled))
            return (styled.string as NSString).substring(with: range)
        }

        /// Each new word on the way through these points.
        func words(_ points: [CGPoint]) async throws -> [String] {
            var words: [String] = []
            for point in points {
                let word = try await word(at: point)
                if words.last != word { words.append(word) }
            }
            return words
        }

        func down(x: CGFloat = 30, height: CGFloat) async throws -> [String] {
            try await words(stride(from: CGFloat(-20), through: height, by: 6).map { CGPoint(x: x, y: $0) })
        }
    }

    @Test func everyKindOfBlockIsFoundWhereItIsDrawn() async throws {
        let reply = """
        # Heading

        Paragraph here.

        - Listed
        - Another

        > Quoted

        ```sh
        firstcommand
        secondcommand
        ```

        | Alpha | Beta |
        |---|---|
        | Gamma | Delta |

        Ending.
        """
        let words = ["Heading", "Paragraph", "Listed", "Another", "Quoted", "firstcommand", "secondcommand", "Alpha", "Gamma", "Ending"]
        let drawn = Drawn(reply)
        #expect(try await drawn.down(height: 420) == words)
        // Empty space to the right belongs to the words on that line, and a table has its own columns.
        #expect(try await drawn.word(at: CGPoint(x: 319, y: 4)) == "Heading")
        #expect(try await Set(drawn.down(x: 110, height: 420)).isSuperset(of: ["Beta", "Delta"]))
    }

    @Test func codeAndTablesScrolledSidewaysAreFoundWhereTheyWereSeen() async throws {
        let columns = (1...6).map { "Column number \($0)" }.joined(separator: " | ")
        let reply = "Above.\n\n```sh\n" + (1...30).map { "word\($0)" }.joined(separator: " ")
            + "\n```\n\n| \(columns) |\n|---|---|---|---|---|---|\n| a | b | c | d | e | f |"
        let drawn = Drawn(reply)
        #expect(try await drawn.word(at: CGPoint(x: 13, y: 90), scrolled: [1: 0]) == "word1")
        // The same place in the block, once by reaching past its edge and once by scrolling it there.
        for shift in [90.0, 240.0] {
            let far = try await drawn.word(at: CGPoint(x: 20 + shift, y: 90))
            #expect(far != "word1")
            #expect(try await drawn.word(at: CGPoint(x: 20, y: 90), scrolled: [1: shift]) == far)
            // Another block stays where it is.
            #expect(try await drawn.word(at: CGPoint(x: 5, y: 8), scrolled: [1: shift]) == "Above")
        }
        #expect(try await drawn.word(at: CGPoint(x: 30, y: 400)) == "a")
        let far = try await drawn.word(at: CGPoint(x: 230, y: 400))
        #expect(far != "a")
        #expect(try await drawn.word(at: CGPoint(x: 30, y: 400), scrolled: [2: 200]) == far)
    }

    @Test func roomBesideAShortParagraphBelongsToIt() async throws {
        // Paragraphs next to each other are drawn as one text, a list item as its own.
        for wider in ["This next paragraph is quite a bit wider.", "- This list item is quite a bit wider."] {
            let drawn = Drawn("Short one.\n\n" + wider)
            #expect(try await drawn.word(at: CGPoint(x: 319, y: 8)) == "one")
            #expect(try await drawn.down(x: 319, height: 60) == ["one", "wider"])
        }
    }

    @Test func wrappedLinesAndEmojiKeepTheirCount() async throws {
        let long = "👩‍👩‍👧 " + (1...60).map { "word\($0)" }.joined(separator: " ")
        let drawn = Drawn(long, verbatim: true)
        let words = try await drawn.down(x: 2, height: 200)
        let numbers = words.compactMap { $0.hasPrefix("word") ? Int($0.dropFirst(4)) : nil }
        #expect(numbers.count > 5)
        // The first word of each line, so they climb by about as many words as fit on one.
        #expect(numbers == numbers.sorted())
        #expect(zip(numbers.dropFirst(), numbers).allSatisfy { (3...9).contains($0 - $1) })
    }

    @Test func aVeryLongMessageDrawnInPartsIsFoundInEachOfThem() async throws {
        let long = (1...120).map { $0.isMultiple(of: 10) ? "" : "line\($0)" }.joined(separator: "\n")
        #expect(OCPlainMessageText.parts(long).count == 3)
        let drawn = Drawn(long, verbatim: true)
        let words = try await drawn.down(height: 2_600)
        #expect(words == (1...119).filter { !$0.isMultiple(of: 10) }.map { "line\($0)" })
    }

    @Test func aPullRequestStatusDoesNotShiftTheWordsAfterIt() async throws {
        let reply = "[#12](https://github.com/example/app/pull/12) a b c d"
        let across = stride(from: CGFloat(0), through: 319, by: 4).map { CGPoint(x: $0, y: 8) }
        let drawn = Drawn(reply)
        #expect(try await drawn.words(across) == ["12", "a", "b", "c", "d"])
    }
    #endif
}

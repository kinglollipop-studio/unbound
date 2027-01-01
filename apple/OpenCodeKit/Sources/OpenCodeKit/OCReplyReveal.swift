import SwiftUI

/// Only the transitions of a typing burst belong to scroll view observation.
@MainActor @Observable
final class OCReplyTyping {
    @ObservationIgnored private(set) var lastKey: ContinuousClock.Instant?
    private(set) var active = false

    func pressed() {
        lastKey = .now
        guard !active else { return }
        active = true
        // Later keys only move the deadline. They don't rebuild the scroll view
        // or cancel and create another task per character.
        Task { [weak self] in
            while let key = self?.lastKey {
                do { try await Task.sleep(until: key + OCReplyReveal.typingWindow, clock: .continuous) }
                catch { return }
                if self?.lastKey == key {
                    self?.active = false
                    return
                }
            }
        }
    }
}

/// OpenCode sends a reply about ten times a second, a few words at a time. This turns those steps into an even
/// flow: the edge moves on a little with every frame, faster when more words are waiting, and new letters fade in.
struct OCReplyReveal: Equatable {
    /// How many letters fade at once.
    static let fade = 18.0
    static let typingWindow: Duration = .seconds(1)
    /// The time in which most of the waiting words appear.
    private static let settle = 0.2
    private static let slowest = 45.0
    private static let finishTime = 0.24
    /// Roughly one line in the compact conversation.
    private static let instantTail = 40.0

    /// The edge, counted in letters. Everything more than `fade` before it is fully visible.
    private(set) var edge: Double

    /// A reply that has just begun starts empty. One that was already underway shows what it has.
    init(existing count: Int) {
        edge = count < 80 ? 0 : Double(count) + Self.fade
    }

    /// During a burst of key input, give the real editor a turn before redrawing
    /// the reply. The reveal edge still advances by elapsed time.
    static func frameInterval(writing: Bool, lastKey: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Duration {
        if writing, let lastKey, lastKey <= now, lastKey.duration(to: now) < typingWindow {
            return .milliseconds(32)
        }
        return .milliseconds(16)
    }

    func moving(_ piece: OCReplyLayout.Piece, revealing: Bool, finalCount: Int? = nil) -> Self? {
        (revealing || finalCount.map(needsFinish) == true) && !isSettled(piece.count, from: piece.start) ? self : nil
    }

    func needsFinish(_ count: Int) -> Bool {
        Double(count) - edge > Self.instantTail
    }

    func finishing(_ count: Int, after seconds: Double) -> Self {
        var next = self
        let progress = max(0, seconds) / Self.finishTime
        if progress >= 1 {
            next.finish(count)
        } else {
            next.edge += (Double(count) + Self.fade - edge) * progress
        }
        return next
    }

    func finished(_ count: Int) -> Bool { edge >= Double(count) + Self.fade }

    mutating func advance(_ seconds: Double, count: Int) {
        let goal = Double(count) + Self.fade
        guard edge < goal else { edge = goal; return }
        let speed = max((goal - edge) / Self.settle, Self.slowest)
        edge = min(goal, edge + speed * min(max(seconds, 0), 0.1))
    }

    mutating func finish(_ count: Int) { edge = Double(count) + Self.fade }

    func opacity(at letter: Int) -> Double { min(1, max(0, (edge - Double(letter)) / Self.fade)) }

    /// The letters of a block that show now, when the block starts at `start`.
    func visible(of count: Int, from start: Int) -> Int { min(count, max(0, Int(edge.rounded(.up)) - start)) }

    func isSettled(_ count: Int, from start: Int) -> Bool { edge >= Double(start + count) + Self.fade }
}

/// A reply split up once per change, so a frame only has to cut its last lines.
struct OCReplyLayout: Equatable {
    struct Piece: Equatable, Identifiable {
        let id: Int
        let block: OCTranscriptBlock
        /// The finished words. Code, tables, drawings and pictures have none: they are drawn from the block itself.
        let words: AttributedString?
        let start: Int
        let count: Int
        /// A list line right below another one.
        var continuesList = false
    }

    let pieces: [Piece]
    let count: Int

    /// Finished replies, so opening a conversation again doesn't format all of it again.
    private struct CacheKey: Hashable {
        let text: String
        let settingsLinks: Bool
    }
    @MainActor private static var finished: [CacheKey: Self] = [:]

    @MainActor static func of(_ text: String, taskLinks: [OCTranscriptReplyLink], settingsLinks: Bool = false) -> Self {
        guard taskLinks.isEmpty else { return Self(text, taskLinks: taskLinks, settingsLinks: settingsLinks) }
        let key = CacheKey(text: text, settingsLinks: settingsLinks)
        if let known = finished[key] { return known }
        let layout = Self(text, settingsLinks: settingsLinks)
        if finished.count >= 400 { finished.removeAll(keepingCapacity: true) }
        finished[key] = layout
        return layout
    }

    init(_ text: String, taskLinks: [OCTranscriptReplyLink] = [], writing: Bool = false, settingsLinks: Bool = false) {
        var blocks = OCTranscriptBlock.parse(text)
        if writing, case .table(let table)? = blocks.last { blocks[blocks.count - 1] = .table(table.closingLastCell()) }
        let linked = taskLinks.contains { $0.grouped != nil }
            ? OCGroupedTaskLinks.styled(blocks, links: taskLinks, settingsLinks: settingsLinks)
            : OCTranscriptBlock.linkedProse(blocks, taskLinks: taskLinks, settingsLinks: settingsLinks)
        var start = 0
        pieces = blocks.enumerated().map { index, block in
            let words: AttributedString?
            let count: Int
            switch block {
            case .prose(let prose), .item(_, _, let prose):
                let source = writing && index == blocks.count - 1 ? Self.closingMarks(prose) : prose
                let styled = linked[index] ?? OCTranscriptBlock.styled(source, files: true, settingsLinks: settingsLinks)
                (words, count) = (styled, styled.characters.count)
            case .heading(_, let text), .quote(let text):
                let styled = OCTranscriptBlock.styled(text, files: true, settingsLinks: settingsLinks)
                (words, count) = (styled, styled.characters.count)
            case .code(_, let code):
                (words, count) = (nil, code.count)
            case .table(let table):
                (words, count) = (nil, table.count)
            case .rule, .drawing, .pictures:
                // Appears whole when the words before it are there.
                (words, count) = (nil, 1)
            }
            defer { start += count }
            var continues = false
            if index > 0, case .item = block, case .item = blocks[index - 1] { continues = true }
            return Piece(id: index, block: block, words: words, start: start, count: count, continuesList: continues)
        }
        count = start
    }

    /// Words arrive before the mark that ends them. Without this, `**` and half a web address show until it comes.
    static func closingMarks(_ prose: String) -> String {
        // The names of a table come before the line that makes it one.
        let lines = prose.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let table = lines.reversed().prefix { $0.drop(while: \.isWhitespace).hasPrefix("|") }.count
        if table > 0, table < 3 { return lines.dropLast(table).joined(separator: "\n") }
        let start = prose.lastIndex(where: \.isNewline).map { prose.index(after: $0) } ?? prose.startIndex
        var line = String(prose[start...])
        if line.count(where: { $0 == "`" }) % 2 == 1 {
            line = line.hasSuffix("`") ? String(line.dropLast()) : line + "`"
        } else {
            if let half = line.firstMatch(of: /!\[[^\[\]]*(?:\](?:\([^()]*)?)?$/) {
                line.removeSubrange(half.range)
            }
            if let half = line.firstMatch(of: /\[([^\[\]]*)\]\([^()\s]*$/) {
                line.replaceSubrange(half.range, with: String(half.1))
            }
            if line.hasSuffix("**") || line.hasSuffix("*") {
                let marks = line.reversed().prefix { $0 == "*" }.count
                let before = line.dropLast(marks)
                // Marks at the end that open something have nothing to format yet.
                if before.isEmpty || before.last?.isWhitespace == true { line = String(before) }
                else if marks == 1, before.ranges(of: "**").count % 2 == 1 { line += "*" }
            }
            if line.ranges(of: "**").count % 2 == 1 {
                while line.last?.isWhitespace == true { line.removeLast() }
                line += "**"
            }
        }
        return String(prose[..<start]) + line
    }
}

extension OCReplyLayout.Piece {
    /// The words up to the edge, the newest ones still faint.
    func words(at reveal: OCReplyReveal, ink: Color) -> AttributedString? {
        guard let words, !reveal.isSettled(count, from: start) else { return words }
        let visible = reveal.visible(of: count, from: start)
        let end = words.characters.index(words.startIndex, offsetBy: visible)
        var shown = AttributedString(words[..<end])
        // Two letters at a time: finer steps can't be seen.
        var upper = shown.endIndex
        var letter = visible
        while letter > 0 {
            let step = min(2, letter)
            let opacity = reveal.opacity(at: start + letter - step)
            if opacity >= 1 { break }
            let lower = shown.characters.index(upper, offsetBy: -step)
            shown[lower..<upper].foregroundColor = ink.opacity(opacity)
            (upper, letter) = (lower, letter - step)
        }
        return shown
    }
}

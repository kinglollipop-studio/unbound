import CoreGraphics
import Foundation

/// The rows of a long conversation that are laid out. Someone who comes back to a line far up needs what is around it.
/// Everything from there to the end would hold up opening, and every letter typed afterwards.
struct OCTranscriptSpan: Equatable {
    typealias Item = OCInternalMessages.Item

    /// About as much as a conversation opens with at its end.
    static let opening: CGFloat = 5_000
    /// Below the line, more than the largest screen.
    static let below: CGFloat = 2_800

    /// Messages at the line to come back to, best one first, for as long as none of them is here.
    var place: [String] = []
    /// The first and last message that are laid out. Nil is the beginning or the end, also of what is still to come.
    var first: String?
    var last: String?
    /// Only the last rows.
    var end = false

    struct Part: Equatable {
        var range = 0..<0
        var count = 0
        /// The same rows whatever is added around them. Nil lays out everything.
        var span: OCTranscriptSpan?
        /// A place is still being looked for, and the end is there until then.
        var searches = false

        var hidesAbove: Bool { range.lowerBound > 0 }
        var hidesBelow: Bool { range.upperBound < count }
    }

    static func part(_ span: Self?, of items: [Item], rows: [OCMessage]) -> Part {
        guard let span, !items.isEmpty else { return pinned(items.indices, in: items) }
        if !span.place.isEmpty {
            if let found = span.place.lazy.compactMap({ index(of: $0, in: items, includeCorrections: true) }).first {
                let end = reach(opening, down: items, from: found)
                return pinned(reach(opening, up: items, from: found)..<(end == items.count ? end : reach(below, down: items, from: found)), in: items)
            }
            var part = pinned(reach(opening, up: items, from: items.count)..<items.count, in: items)
            (part.span, part.searches) = (span, true)
            return part
        }
        if span.end { return pinned(reach(opening, up: items, from: items.count)..<items.count, in: items) }
        let first = span.first.flatMap { near($0, in: items, rows: rows, later: true) } ?? 0
        let last = span.last.flatMap { near($0, in: items, rows: rows, later: false) } ?? items.count - 1
        return pinned(first..<max(first, last) + 1, in: items)
    }

    static func pinned(_ range: Range<Int>, in items: [Item]) -> Part {
        let first = range.lowerBound > 0 ? items[range.lowerBound].first.id : nil
        let last = range.upperBound < items.count ? items[range.upperBound - 1].messages.last?.id : nil
        return .init(range: range, count: items.count, span: first == nil && last == nil ? nil : .init(first: first, last: last))
    }

    /// The rows after `from` that together are about `height` tall.
    static func reach(_ height: CGFloat, down items: [Item], from: Int) -> Int {
        var end = from, sum: CGFloat = 0
        while end < items.count, sum < height { sum += items[end].likelyHeight; end += 1 }
        return end
    }

    static func reach(_ height: CGFloat, up items: [Item], from: Int) -> Int {
        var start = from, sum: CGFloat = 0
        while start > 0, sum < height { start -= 1; sum += items[start].likelyHeight }
        return start
    }

    private static func index(of id: String, in items: [Item], later: Bool = true, includeCorrections: Bool = false) -> Int? {
        func holds(_ item: Item) -> Bool {
            item.first.id == id || (includeCorrections && item.correctionIDs.contains(id)) || item.rest.contains { $0.id == id }
        }
        return later ? items.firstIndex(where: holds) : items.lastIndex(where: holds)
    }

    /// A message that was folded away or deleted since leaves its spot to the next one.
    private static func near(_ id: String, in items: [Item], rows: [OCMessage], later: Bool) -> Int? {
        if let found = index(of: id, in: items, later: later) { return found }
        guard let start = rows.firstIndex(where: { $0.id == id }) else { return nil }
        let others = later ? Array(rows[start...]) : rows[...start].reversed()
        return others.lazy.compactMap { index(of: $0.id, in: items, later: later) }.first
    }
}

private extension OCInternalMessages.Item {
    /// A guess from its words, between a phone and a wide window. Too low only lays out a few rows more.
    var likelyHeight: CGFloat {
        guard let message = displayedMessage else { return 30 }
        let words = (message.text?.utf8.count ?? 0) + message.parts.reduce(0) { $0 + ($1.transcriptText?.utf8.count ?? 0) }
        return 40 + CGFloat(words) / 3
    }
}

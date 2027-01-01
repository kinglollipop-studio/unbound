import Foundation

/// What became of something an agent wrote earlier. OpenCode never changes a stored message, so the finished
/// tool call that carries the update is its record, and the app draws it onto the older message.
struct OCMessageUpdate: Sendable, Equatable {
    static let key = "unbound.update"

    /// The outdated words, copied from the message.
    let words: String
    let now: String
    /// Everything the message said is outdated.
    let all: Bool
    let date: Date?

    init(words: String, now: String, all: Bool = false, date: Date? = nil) {
        self.words = words
        self.now = now
        self.all = all
        self.date = date
    }

    /// By message, in the order they were made.
    static func read(_ rows: [OCMessage]) -> [String: [OCMessageUpdate]] {
        var result: [String: [OCMessageUpdate]] = [:]
        for row in rows where row.type == "assistant" {
            for part in row.raw["content"].array where part["type"] == "tool" && part["state"]["status"] == "completed" {
                // One call can settle several questions.
                for update in part["state"]["metadata"][key].array {
                    guard let id = update["messageID"].string, id != row.id, let now = OCPlan.words(update["now"]) else { continue }
                    result[id, default: []].append(.init(words: update["words"].string ?? "", now: now,
                                                         all: update["all"].bool ?? false, date: row.createdAt))
                }
            }
        }
        return result
    }

    /// A few words for a few words, such as a new day, change right in their sentence.
    var isSmall: Bool {
        !all && now.count <= 32 && words.count <= 32 && !now.contains { $0.isNewline || ".!?".contains($0) }
    }
}

/// An earlier message as it stands now.
struct OCUpdatedText: Equatable {
    /// The new state on top, and when it was written.
    private(set) var now: OCMessageUpdate?
    /// The message in Markdown, with what no longer holds crossed out.
    private(set) var text: String
    /// All of it is outdated and too long to stay in view.
    private(set) var folds = false
    /// The words it crosses out and the ones it puts in, in Markdown.
    private(set) var crossed: Set<String> = []
    private(set) var added: Set<String> = []

    /// `last` is the message's last text. What names no words in any of them belongs there.
    init(_ original: String, updates: [OCMessageUpdate], last: Bool) {
        text = original
        var small: [(words: Range<String.Index>, now: String)] = []
        var struck: [Range<String.Index>] = []
        for update in updates {
            let place = update.words.isEmpty ? nil : original.range(of: update.words, options: [.caseInsensitive, .backwards])
            if update.all {
                guard last else { continue }
                now = update
                small = []
                struck = Self.lines(of: original)
                folds = original.count > 160 || struck.count > 2
            } else if update.isSmall, let place, Self.takesMarks(place, in: original), !struck.contains(where: { $0.overlaps(place) }) {
                small.removeAll { $0.words.overlaps(place) }
                small.append((place, update.now))
            } else if let place {
                now = update
                let lines = Self.lines(of: original).filter { $0.overlaps(place) }
                for sentence in lines.count > 1 ? lines : [Self.sentence(around: place, in: original)].compactMap({ $0 }) {
                    small.removeAll { $0.words.overlaps(sentence) }
                    struck.removeAll { $0.overlaps(sentence) }
                    struck.append(sentence)
                }
            } else if last { now = update }
        }
        guard !folds else { return }
        crossed = Set((struck + small.map(\.words)).map { String(original[$0]) })
        added = Set(small.map(\.now))
        let marks = struck.map { (range: $0, with: "~~\(original[$0])~~") }
            + small.map { (range: $0.words, with: "~~\(original[$0.words])~~ **\($0.now)**") }
        for mark in marks.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
            text.replaceSubrange(mark.range, with: mark.with)
        }
    }

    /// Lines of prose without what starts a heading, a quote or a point in a list. Code and tables stay as they are.
    private static func lines(of text: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var code = false
        text.enumerateSubstrings(in: text.startIndex..., options: [.byLines, .substringNotRequired]) { _, range, _, _ in
            let line = text[range].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { code.toggle(); return }
            guard !code, !line.isEmpty, !line.hasPrefix("|"), !line.contains("~~") else { return }
            var words = text[range]
            if let start = words.prefixMatch(of: /\s*(?:(?:>|#{1,6}|[-*+](?:\s+\[[ xX]\])?|\d{1,3}[.)])\s+)*/) {
                words = words[start.range.upperBound...]
            }
            while let last = words.last, last.isWhitespace { words = words.dropLast() }
            // A line of dashes isn't words.
            guard words.contains(where: { $0.isLetter || $0.isNumber }) else { return }
            result.append(words.startIndex..<words.endIndex)
        }
        return result
    }

    private static func takesMarks(_ range: Range<String.Index>, in text: String) -> Bool {
        guard lines(of: text).contains(where: { $0.lowerBound <= range.lowerBound && range.upperBound <= $0.upperBound }) else { return false }
        return balanced(text[range])
    }

    /// Emphasis, code and links that begin and end inside.
    private static func balanced(_ part: Substring) -> Bool {
        let strong = part.ranges(of: "**").count, stars = part.count { $0 == "*" }, ticks = part.count { $0 == "`" }
        return strong.isMultiple(of: 2) && stars.isMultiple(of: 2) && ticks.isMultiple(of: 2)
            && part.count { $0 == "[" } == part.count { $0 == "]" } && part.count { $0 == "(" } == part.count { $0 == ")" }
            && part.first?.isWhitespace == false && part.last?.isWhitespace == false
    }

    /// The whole line when its sentences can't be told apart, or when a mark would cut through emphasis.
    private static func sentence(around place: Range<String.Index>, in text: String) -> Range<String.Index>? {
        guard let line = lines(of: text).first(where: { $0.lowerBound <= place.lowerBound && place.lowerBound < $0.upperBound }) else { return nil }
        var first = line.lowerBound, end = line.upperBound
        var index = line.lowerBound
        while index < line.upperBound {
            let after = text.index(after: index)
            if ".!?".contains(text[index]) {
                // The marks that close emphasis or a quote still belong to this sentence.
                var close = after
                while close < line.upperBound, "*_\"”’)".contains(text[close]) { close = text.index(after: close) }
                if close < line.upperBound, text[close].isWhitespace {
                    let next = text[close..<line.upperBound].firstIndex { !$0.isWhitespace } ?? line.upperBound
                    // An abbreviation or a number goes on in small letters.
                    if next < line.upperBound, !text[next].isLowercase {
                        if close <= place.lowerBound { first = next } else if close >= place.upperBound { end = close; break }
                    }
                }
            }
            index = after
        }
        let range = first..<end
        return balanced(text[range]) ? range : line
    }
}

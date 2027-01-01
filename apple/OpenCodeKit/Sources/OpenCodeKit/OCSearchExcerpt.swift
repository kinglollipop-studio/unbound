import Foundation

/// The excerpt is cut when the search finds the result, not when the row comes on screen.
struct OCSearchExcerpt: Equatable {
    let before: String
    let match: String
    let after: String

    init?(_ text: String, query: String) {
        let source = text as NSString
        let found = source.localizedStandardRange(of: query)
        guard found.location != NSNotFound,
              let range = Range(source.rangeOfComposedCharacterSequences(for: found), in: text) else { return nil }

        // Only look at the few characters we'll show. A sentence or line boundary
        // is preferable to clipping a word; the match itself is never clipped here.
        var start = text.index(range.lowerBound, offsetBy: -26, limitedBy: text.startIndex) ?? text.startIndex
        if let boundary = text[start..<range.lowerBound].indices.last(where: { Self.endsSentence(text, at: $0) }) {
            start = text.index(after: boundary)
        } else if start > text.startIndex, !text[text.index(before: start)].isWhitespace,
                  let space = text[start..<range.lowerBound].firstIndex(where: \.isWhitespace) {
            start = text.index(after: space)
        }
        while start < range.lowerBound, text[start].isWhitespace { text.formIndex(after: &start) }

        var end = text.index(range.upperBound, offsetBy: 112, limitedBy: text.endIndex) ?? text.endIndex
        if let boundary = text[range.upperBound..<end].indices.first(where: { Self.endsSentence(text, at: $0) }) {
            end = text[boundary].isNewline ? boundary : text.index(after: boundary)
        } else if end < text.endIndex, !text[end].isWhitespace,
                  let space = text[range.upperBound..<end].lastIndex(where: \.isWhitespace) {
            end = space
        }
        while end > range.upperBound, text[text.index(before: end)].isWhitespace { text.formIndex(before: &end) }

        before = (start > text.startIndex ? "… " : "") + text[start..<range.lowerBound]
        match = String(text[range])
        after = String(text[range.upperBound..<end]) + (end < text.endIndex ? " …" : "")
    }

    private static func endsSentence(_ text: String, at index: String.Index) -> Bool {
        let character = text[index]
        if character.isNewline || "。！？".contains(character) { return true }
        guard ".!?".contains(character) else { return false }
        let next = text.index(after: index)
        return next == text.endIndex || text[next].isWhitespace
    }
}

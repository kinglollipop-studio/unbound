import SwiftUI

/// The parts of a reply that are laid out on their own.
enum OCTranscriptBlock: Equatable, Sendable {
    case prose(String)
    case heading(level: Int, text: String)
    case item(marker: String, depth: Int, text: String)
    case quote(String)
    case table(OCTranscriptTable)
    case rule
    case code(language: String?, text: String)
    case drawing(OCDrawing)
    case pictures([OCReplyPicture])

    static func parse(_ text: String) -> [Self] {
        var reader = Reader()
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var index = 0
        while index < lines.count { index += reader.read(lines[index...]) }
        reader.finish()
        return reader.blocks
    }

    private struct Reader {
        var blocks: [OCTranscriptBlock] = []
        private var prose: [Substring] = []
        private var quote: [Substring] = []
        private var code: [Substring] = []
        private var open: OCMarkdownFence?
        /// How far in each list around the current line starts.
        private var lists: [Int] = []
        private var blank = false

        /// Takes one line, or a whole table, and says how many lines that was.
        mutating func read(_ lines: ArraySlice<Substring>) -> Int {
            guard let line = lines.first else { return 1 }
            if let fence = open {
                if let listIndent = fence.listContentIndent, Self.indent(line) < listIndent,
                   !line.allSatisfy(\.isWhitespace) {
                    // The list item ends before this line. Read it again as prose, a sibling item, or another block.
                    endCode(fence)
                } else {
                    if fence.closes(line) {
                        endCode(fence)
                    } else {
                        code.append(line.dropFirst(line.prefix(fence.indent).prefix { $0 == " " }.count))
                    }
                    return 1
                }
            }
            if line.allSatisfy(\.isWhitespace) {
                endQuote()
                if !prose.isEmpty { prose.append("") }
                blank = true
                return 1
            }
            defer { blank = false }
            if let fence = OCMarkdownFence(line, inList: !lists.isEmpty), fence.marker != "`" || !fence.info.contains("`") {
                endText()
                open = fence
                return 1
            }
            if let quoted = Self.quoted(line) {
                endProse()
                quote.append(quoted)
                return 1
            }
            if let heading = Self.heading(line) {
                endText()
                lists = []
                blocks.append(heading)
                return 1
            }
            if Self.isRule(line) {
                endText()
                lists = []
                blocks.append(.rule)
                return 1
            }
            if let pictures = OCReplyPicture.line(line) {
                endText()
                // Pictures under each other stand side by side.
                if case .pictures(let above)? = blocks.last { blocks[blocks.count - 1] = .pictures(above + pictures) }
                else { blocks.append(.pictures(pictures)) }
                return 1
            }
            if line.contains("|"), let (table, count) = OCTranscriptTable.read(lines) {
                endText()
                blocks.append(.table(table))
                return count
            }
            let indent = Self.indent(line)
            if indent <= 3 || !lists.isEmpty, let fence = Self.itemFence(line) {
                endText()
                noteList(at: indent)
                open = fence
                return 1
            }
            if let (marker, text) = Self.item(line), indent <= 3 || !lists.isEmpty {
                endText()
                noteList(at: indent)
                blocks.append(.item(marker: marker, depth: min(lists.count - 1, 5), text: text))
                return 1
            }
            if quote.last?.contains(where: { !$0.isWhitespace }) == true {
                // A quoted paragraph goes on until a blank line, with or without its mark.
                quote.append(line.drop(while: \.isWhitespace))
                return 1
            }
            endQuote()
            if indent >= 2, !lists.isEmpty, prose.isEmpty, case .item(let marker, let depth, let text)? = blocks.last {
                // The rest of an item that goes on below its first line.
                let more = line.trimmingCharacters(in: .whitespaces)
                blocks[blocks.count - 1] = .item(marker: marker, depth: depth, text: text + (blank ? "\n\n" : "\n") + more)
                return 1
            }
            if indent == 0 { lists = [] }
            prose.append(line)
            return 1
        }

        private mutating func noteList(at indent: Int) {
            while let last = lists.last, last > indent { lists.removeLast() }
            if lists.last != indent { lists.append(indent) }
        }

        mutating func finish() {
            if let open { endCode(open) }
            endText()
        }

        private mutating func endText() {
            endQuote()
            endProse()
        }

        private mutating func endProse() {
            let text = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { blocks.append(.prose(text)) }
            prose = []
        }

        private mutating func endQuote() {
            let text = quote.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.isEmpty { blocks.append(.quote(text)) }
            quote = []
        }

        private mutating func endCode(_ fence: OCMarkdownFence) {
            let source = code.joined(separator: "\n")
            if let drawing = OCDrawing(info: fence.info, source: source) {
                blocks.append(.drawing(drawing))
            } else {
                let language = fence.info.split(whereSeparator: \.isWhitespace).first.map(String.init)
                blocks.append(.code(language: language, text: source))
            }
            code = []
            open = nil
        }

        private static func indent(_ line: Substring) -> Int {
            line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        }

        private static func heading(_ line: Substring) -> OCTranscriptBlock? {
            let level = line.prefix { $0 == "#" }.count
            let rest = line.dropFirst(level)
            guard (1...6).contains(level), rest.first?.isWhitespace == true else { return nil }
            return .heading(level: level, text: rest.trimmingCharacters(in: .whitespaces))
        }

        private static func isRule(_ line: Substring) -> Bool {
            guard indent(line) <= 3 else { return false }
            let marks = line.filter { !$0.isWhitespace }
            guard let mark = marks.first, "-*_".contains(mark) else { return false }
            return marks.count >= 3 && marks.allSatisfy { $0 == mark }
        }

        private static func quoted(_ line: Substring) -> Substring? {
            guard indent(line) <= 3 else { return nil }
            let body = line.drop(while: \.isWhitespace)
            guard body.first == ">" else { return nil }
            let text = body.dropFirst()
            let words = text.first == " " ? text.dropFirst() : text
            // A quoted list fence must keep the Markdown marker for readers of the nested blocks.
            if itemFence(words) != nil { return words }
            guard let (marker, rest) = item(words) else { return words }
            return Substring(String(words.prefix { $0 == " " }) + marker + " " + rest)
        }

        private static func itemFence(_ line: Substring) -> OCMarkdownFence? {
            guard let (_, rest) = listMarker(line) else { return nil }
            let spaces = rest.prefix { $0 == " " }.count
            guard (1...4).contains(spaces) else { return nil }
            let content = rest.dropFirst(spaces)
            let column = indent(line) + (line.drop(while: \.isWhitespace).count - content.count)
            guard let fence = OCMarkdownFence(content, listContentIndent: column), fence.marker != "`" || !fence.info.contains("`") else { return nil }
            return fence
        }

        private static func listMarker(_ line: Substring) -> (marker: String, rest: Substring)? {
            let body = line.drop(while: \.isWhitespace)
            guard let mark = body.first else { return nil }
            let rest: Substring
            var marker = "•"
            if "-+*".contains(mark) {
                rest = body.dropFirst()
            } else {
                let digits = body.prefix { $0.isASCII && $0.isNumber }
                guard (1...3).contains(digits.count), let end = body.dropFirst(digits.count).first, end == "." || end == ")"
                else { return nil }
                marker = String(digits) + String(end)
                rest = body.dropFirst(digits.count + 1)
            }
            guard rest.first?.isWhitespace == true else { return nil }
            return (marker, rest)
        }

        private static func item(_ line: Substring) -> (marker: String, text: String)? {
            guard let (symbol, rest) = listMarker(line) else { return nil }
            var marker = symbol
            var text = rest.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            for (box, sign) in [("[ ] ", "☐"), ("[x] ", "☑"), ("[X] ", "☑")] where text.hasPrefix(box) {
                marker = sign
                text = String(text.dropFirst(box.count))
            }
            return (marker, text)
        }
    }

    /// The words of a block that may name a task or link to something.
    var linkable: String? {
        switch self {
        case .prose(let text), .item(_, _, let text): text
        case .heading, .quote, .table, .rule, .code, .drawing, .pictures: nil
        }
    }
}

/// A table in a reply. Its cells keep their own formatting.
struct OCTranscriptTable: Equatable, Sendable {
    enum Side: Sendable { case leading, center, trailing }

    let header: [String]
    let sides: [Side]
    var rows: [[String]]

    var count: Int { (header + rows.joined()).reduce(0) { $0 + $1.count + 1 } }

    /// The rows that show once this many letters have been written.
    func prefix(_ letters: Int) -> Self {
        var left = letters - header.reduce(0) { $0 + $1.count + 1 }
        var part = self
        part.rows = rows.filter { row in
            defer { left -= row.reduce(0) { $0 + $1.count + 1 } }
            return left > 0
        }
        return part
    }

    /// The cell being written, without half a web address or a mark that nothing ends yet.
    func closingLastCell() -> Self {
        guard let row = rows.indices.last, let cell = rows[row].lastIndex(where: { !$0.isEmpty }) else { return self }
        var table = self
        table.rows[row][cell] = OCReplyLayout.closingMarks(table.rows[row][cell])
        return table
    }

    /// A row of names, a row of dashes with as many columns, and every row after that.
    static func read(_ lines: ArraySlice<Substring>) -> (table: Self, lines: Int)? {
        guard let names = lines.first, let dashes = lines.dropFirst().first, let edges = sides(dashes) else { return nil }
        let header = cells(names)
        guard header.count == edges.count else { return nil }
        let body = lines.dropFirst(2).prefix { $0.contains("|") && !$0.allSatisfy(\.isWhitespace) }
        let rows = body.map { line -> [String] in
            let row = cells(line).prefix(header.count)
            return row + Array(repeating: "", count: header.count - row.count)
        }
        return (Self(header: header, sides: edges, rows: rows), body.count + 2)
    }

    private static func sides(_ line: Substring) -> [Side]? {
        guard line.contains("|"), line.contains("-") else { return nil }
        var sides: [Side] = []
        for cell in cells(line) {
            let dashes = cell.drop { $0 == ":" }.prefix { $0 == "-" }
            let first = cell.hasPrefix(":"), last = cell.hasSuffix(":")
            guard !dashes.isEmpty, dashes.count + (first ? 1 : 0) + (last ? 1 : 0) == cell.count else { return nil }
            sides.append(last ? (first ? .center : .trailing) : .leading)
        }
        return sides
    }

    private static func cells(_ line: Substring) -> [String] {
        var cells: [String] = []
        var cell = ""
        var escaped = false
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        for character in text {
            if escaped {
                if character != "|" { cell.append("\\") }
                cell.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(cell)
                cell = ""
            } else {
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        // The last bar ends the row. Without it, the row ends with its last cell.
        if !cell.allSatisfy(\.isWhitespace) || cells.isEmpty { cells.append(cell) }
        return cells.map {
            $0.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        }
    }
    struct Styled: Equatable {
        struct Cell: Equatable {
            let words: AttributedString
            let plain: String
            let hasLink: Bool

            init(_ text: String, files: Bool, settingsLinks: Bool = false) {
                let styled = OCTranscriptBlock.styled(text, files: files, settingsLinks: settingsLinks)
                words = styled
                plain = String(styled.characters)
                hasLink = styled.runs.contains { $0.link != nil }
            }
        }

        let header: [Cell]
        let rows: [[Cell]]

        func label(_ row: Int, _ column: Int) -> String {
            [header[column].plain, rows[row][column].plain].filter { !$0.isEmpty }.joined(separator: ": ")
        }
    }

    func styled(files: Bool = false, settingsLinks: Bool = false) -> Styled {
        Styled(header: header.map { Styled.Cell($0, files: files, settingsLinks: settingsLinks) },
               rows: rows.map { $0.map { Styled.Cell($0, files: files, settingsLinks: settingsLinks) } })
    }
}

struct OCTranscriptTableView: View {
    let table: OCTranscriptTable
    var growing = false
    /// Without a box around it, as in a finished document.
    var open = false
    var files = false
    var settingsLinks = false
    @Environment(\.duetPalette) private var palette
    @ScaledMetric(relativeTo: .callout) private var narrowest = 96.0
    @ScaledMetric(relativeTo: .callout) private var widest = 300.0
    @State private var space: CGFloat = 0
    @State private var filled: CGFloat = .infinity
    @State private var onScreen = false
    @State private var cache = Cache()
    @Environment(\.ocOutOfSight) private var outOfSight

    @MainActor
    private final class Cache {
        private var source: OCTranscriptTable?
        private var files = false
        private var settingsLinks = false
        private var rendered: OCTranscriptTable.Styled?

        func styled(for table: OCTranscriptTable, files: Bool, settingsLinks: Bool) -> OCTranscriptTable.Styled {
            if source == table, self.files == files, self.settingsLinks == settingsLinks, let rendered { return rendered }
            let next = table.styled(files: files, settingsLinks: settingsLinks)
            source = table
            self.files = files
            self.settingsLinks = settingsLinks
            rendered = next
            return next
        }
    }

    var body: some View {
        let styled = cache.styled(for: table, files: files, settingsLinks: settingsLinks)
        ScrollView(.horizontal) {
            OCTableLayout(columns: table.header.count, space: space, narrowest: narrowest, widest: widest) {
                ForEach(styled.header.indices, id: \.self) { column in
                    cell(styled.header[column].words, column: column, last: styled.rows.isEmpty)
                        .fontWeight(.semibold)
                        .foregroundStyle(open ? AnyShapeStyle(palette.muted) : AnyShapeStyle(.foreground))
                        .background(open ? Color.clear : palette.subtle)
                        .accessibilityAddTraits(.isHeader)
                }
                ForEach(styled.rows.indices, id: \.self) { row in
                    ForEach(styled.header.indices, id: \.self) { column in
                        let item = styled.rows[row][column]
                        cell(item.words, column: column, last: row == styled.rows.count - 1)
                            // On the Mac, selectable text and its own label ask each other without end, so the
                            // label goes on an element around the text. One with a link keeps the text inside it.
                            .accessibilityElement(children: item.hasLink ? .contain : .ignore)
                            .accessibilityLabel(Text(verbatim: styled.label(row, column)))
                            .accessibilityAddTraits(item.hasLink ? [] : .isStaticText)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { filled = $0 }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .ocSidewaysScroll()
        .clipShape(RoundedRectangle(cornerRadius: open ? 0 : 13))
        .overlay { if !open { RoundedRectangle(cornerRadius: 13).strokeBorder(palette.border, lineWidth: 1) } }
        // The border ends where a small table does.
        .frame(maxWidth: filled, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { space = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Table")
        // Its cells only know where they are in the table's own sideways scrolling.
        .environment(\.ocOutOfSight, outOfSight || !onScreen)
        .onScrollVisibilityChange(threshold: 0.01) { onScreen = $0 }
    }

    private func cell(_ words: AttributedString, column: Int, last: Bool) -> some View {
        let side = table.sides[column]
        return OCReplyWords(words: words, growing: growing)
            .font(.callout)
            .multilineTextAlignment(side == .trailing ? .trailing : side == .center ? .center : .leading)
            .padding(.leading, open && column == 0 ? 0 : 12).padding(.trailing, 12).padding(.vertical, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: side == .trailing ? .topTrailing : side == .center ? .top : .topLeading)
            .overlay(alignment: .bottom) {
                if !last { palette.border.frame(height: 1) }
            }
    }
}

/// Gives every column the width its words need, and narrows the wide ones until the table fits. Only a table with
/// more columns than that allows scrolls sideways.
struct OCTableLayout: Layout {
    let columns: Int
    let space: CGFloat
    let narrowest: CGFloat
    let widest: CGFloat

    struct Plan {
        var space: CGFloat?
        var widths: [CGFloat] = []
        var heights: [CGFloat] = []
    }

    /// Column widths that fill no more than `space`, taking first from the widest.
    static func widths(_ ideal: [CGFloat], space: CGFloat, narrowest: CGFloat, widest: CGFloat) -> [CGFloat] {
        let wanted = ideal.map { min($0, widest) }
        guard space > 0, wanted.reduce(0, +) > space else { return wanted }
        let least = wanted.map { min($0, narrowest) }
        guard least.reduce(0, +) < space else { return least }
        var low = narrowest, high = widest
        for _ in 0..<24 {
            let middle = (low + high) / 2
            if wanted.reduce(0, { $0 + min($1, middle) }) > space { high = middle } else { low = middle }
        }
        return wanted.map { min($0, low).rounded(.down) }
    }

    func makeCache(subviews: Subviews) -> Plan { Plan() }

    func updateCache(_ cache: inout Plan, subviews: Subviews) { cache = Plan() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Plan) -> CGSize {
        plan(subviews, &cache)
        return CGSize(width: cache.widths.reduce(0, +), height: cache.heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Plan) {
        plan(subviews, &cache)
        var y = bounds.minY
        for (row, height) in cache.heights.enumerated() {
            var x = bounds.minX
            for (column, width) in cache.widths.enumerated() {
                let index = row * columns + column
                if subviews.indices.contains(index) {
                    subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: width, height: height))
                }
                x += width
            }
            y += height
        }
    }

    private func plan(_ subviews: Subviews, _ cache: inout Plan) {
        guard columns > 0, cache.space != space else { return }
        var ideal = Array(repeating: CGFloat.zero, count: columns)
        for index in subviews.indices {
            let width = subviews[index].sizeThatFits(.unspecified).width.rounded(.up)
            ideal[index % columns] = max(ideal[index % columns], width)
        }
        let widths = Self.widths(ideal, space: space, narrowest: narrowest, widest: widest)
        var heights = Array(repeating: CGFloat.zero, count: (subviews.count + columns - 1) / columns)
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: widths[index % columns], height: nil))
            heights[index / columns] = max(heights[index / columns], size.height.rounded(.up))
        }
        cache = Plan(space: space, widths: widths, heights: heights)
    }
}

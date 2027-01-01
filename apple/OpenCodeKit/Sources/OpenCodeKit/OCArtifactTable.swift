import SwiftUI

/// The rows of a CSV or TSV file. The first row names the columns.
struct OCTable: Equatable, Sendable {
    var header: [String] = []
    var rows: [[String]] = []
    /// A last row that starts with "Total" stays last, whatever the order.
    var total: [String]?
    /// "1,5" is one and a half in files that separate their columns with semicolons.
    private var decimalComma = false

    init?(_ text: String, separator: Character? = nil) {
        let separator = separator ?? Self.separator(text)
        var records = Self.records(text, separator: separator).filter { $0.contains { !$0.isEmpty } }
        guard let first = records.first, first.count > 1 else { return nil }
        records.removeFirst()
        let width = records.reduce(first.count) { max($0, $1.count) }
        // Every row gets as many cells as the longest one, so one broken row could fill the memory. Such a file shows as text.
        guard width <= 1_000, width * (records.count + 1) <= 1_000_000 else { return nil }
        func pad(_ row: [String]) -> [String] { row + Array(repeating: "", count: width - row.count) }
        header = pad(first)
        rows = records.map(pad)
        if rows.count > 1, let last = rows.last?.first?.lowercased(), last == "total" || last.hasPrefix("total ") {
            total = rows.removeLast()
        }
        decimalComma = separator == ";"
    }

    static func covers(_ path: String) -> Bool {
        ["csv", "tsv"].contains((path as NSString).pathExtension.lowercased())
    }

    private static func separator(_ text: String) -> Character {
        var rest = text[...]
        if rest.first == "\u{FEFF}" { rest.removeFirst() }
        var line: Substring = ""
        while !rest.isEmpty {
            let next = rest.prefix { !$0.isNewline }
            rest = rest.dropFirst(next.count)
            if rest.first?.isNewline == true { rest.removeFirst() }
            if next.contains(where: { !$0.isWhitespace }) { line = next; break }
        }
        var quoted = false
        var canQuote = true
        var (tabs, commas, semicolons) = (0, 0, 0)
        var scan = line[...]
        while let character = scan.popFirst() {
            if quoted {
                if character != "\"" { continue }
                if scan.first == "\"" { scan.removeFirst() } else { quoted = false }
            } else if character == "\"", canQuote {
                quoted = true
                canQuote = false
            } else if character == "\t" {
                tabs += 1
                canQuote = true
            } else if character == "," {
                commas += 1
                canQuote = true
            } else if character == ";" {
                semicolons += 1
                canQuote = true
            } else if !character.isWhitespace {
                canQuote = false
            }
        }
        if tabs > 0 { return "\t" }
        return semicolons > commas ? ";" : ","
    }

    /// Quoted fields may hold separators, line breaks and doubled quotes.
    private static func records(_ text: String, separator: Character) -> [[String]] {
        var records: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var rest = text[...]
        if rest.first == "\u{FEFF}" { rest.removeFirst() }
        func endField() {
            row.append(field.trimmingCharacters(in: .whitespaces))
            field = ""
        }
        while let character = rest.popFirst() {
            if quoted {
                if character != "\"" { field.append(character) }
                else if rest.first == "\"" { field.append("\""); rest.removeFirst() }
                else { quoted = false }
            } else if character == "\"", field.allSatisfy(\.isWhitespace) {
                field = ""
                quoted = true
            } else if character == separator {
                endField()
            } else if character.isNewline {
                endField()
                records.append(row)
                row = []
            } else {
                field.append(character)
            }
        }
        if !field.isEmpty || !row.isEmpty { endField(); records.append(row) }
        return records
    }

    /// The number in a cell such as "$1,200", "(45)" or "12%".
    static func number(_ cell: String, decimalComma: Bool = false) -> Double? {
        let hasComma = cell.contains(",")
        let normalized = decimalComma && hasComma
            ? cell.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".") : cell
        var text = normalized.filter { !"$€£¥,% ".contains($0) }
        if text.hasPrefix("("), text.hasSuffix(")") { text = "-" + text.dropFirst().dropLast() }
        // Semicolon tables follow European decimal-comma rules, so dot-only groups of three read as thousands.
        if decimalComma, !hasComma, Self.usesThousandsPoints(text) {
            text.removeAll { $0 == "." }
        }
        guard text.contains(where: \.isNumber), text.allSatisfy({ $0.isASCII && ($0.isNumber || "+-.eE".contains($0)) }) else { return nil }
        return Double(text)
    }

    private static func usesThousandsPoints(_ text: String) -> Bool {
        let body = text.hasPrefix("-") || text.hasPrefix("+") ? text.dropFirst() : text[...]
        let groups = body.split(separator: ".", omittingEmptySubsequences: false)
        guard groups.count >= 2, let first = groups.first,
              (1...3).contains(first.count), first.first != "0",
              first.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return groups.dropFirst().allSatisfy { $0.count == 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    func isNumeric(_ column: Int) -> Bool {
        let cells = rows.map { $0[column] }.filter { !$0.isEmpty && $0 != "-" }
        return !cells.isEmpty && cells.allSatisfy { Self.number($0, decimalComma: decimalComma) != nil }
    }

    /// Empty cells come last in both directions.
    @concurrent func sorted(by column: Int, ascending: Bool) async throws -> [[String]] {
        try Task.checkCancellation()
        let numeric = isNumeric(column)
        return try rows.enumerated().sorted { a, b in
            try Task.checkCancellation()
            let (left, right) = (a.element[column], b.element[column])
            if left.isEmpty != right.isEmpty { return right.isEmpty }
            let order: ComparisonResult = if numeric, let x = Self.number(left, decimalComma: decimalComma),
                                            let y = Self.number(right, decimalComma: decimalComma) {
                x == y ? .orderedSame : x < y ? .orderedAscending : .orderedDescending
            } else { left.localizedStandardCompare(right) }
            guard order != .orderedSame else { return a.offset < b.offset }
            return (order == .orderedAscending) == ascending
        }.map(\.element)
    }
}

/// Keeps the last displayed rows until the newest request finishes.
@MainActor @Observable
final class OCTableSort {
    struct Order {
        let column: Int
        let ascending: Bool
    }

    private(set) var pending: Order?
    private var result: (order: Order, rows: [[String]])?
    @ObservationIgnored private var job: Task<Void, Never>?

    var order: Order? { result?.order }
    var rows: [[String]]? { result?.rows }

    /// Numbers and amounts start with the largest. Names start with A.
    @discardableResult
    func select(_ column: Int, numeric: Bool, in table: OCTable) -> Task<Void, Never> {
        let previous = pending ?? order
        let ascending = previous?.column == column ? previous?.ascending == false : !numeric
        let request = Order(column: column, ascending: ascending)
        job?.cancel()
        pending = request
        let task = Task { [weak self] in
            guard let rows = try? await table.sorted(by: column, ascending: ascending),
                  !Task.isCancelled, let self else { return }
            self.result = (request, rows)
            self.pending = nil
            self.job = nil
        }
        job = task
        return task
    }

    func cancel() {
        job?.cancel()
        job = nil
        pending = nil
    }

    func reset() {
        cancel()
        result = nil
    }
}

/// A table to read and sort. Several tables in one artifact switch at the top.
struct OCArtifactTable: View {
    let table: OCTable
    let title: String
    /// The other tables of the artifact, by path.
    var tables: [String] = []
    var selected = ""
    var onSelect: (String) -> Void = { _ in }
    var place: OCPagePlace?
    @Environment(OCArtifactComments.self) private var comments: OCArtifactComments?
    @Environment(\.duetPalette) private var palette
    @ScaledMetric(relativeTo: .body) private var letter = 9.0
    @ScaledMetric(relativeTo: .body) private var rowHeight = 46.0
    private static let gap: CGFloat = 16
    @State private var sort = OCTableSort()
    @State private var numeric: [Bool] = []

    var body: some View {
        GeometryReader { space in
            let widths = widths(in: space.size.width - 40)
            let shown = sort.rows ?? table.rows
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    heading
                    Section {
                        ForEach(shown.indices, id: \.self) { index in
                            line(shown[index], widths, weight: .regular)
                            Divider().overlay(palette.border)
                        }
                        if let total = table.total {
                            Rectangle().fill(palette.ink).frame(height: 1.5)
                            line(total, widths, weight: .semibold)
                        }
                    } header: { names(widths) }
                }
                .frame(width: widths.reduce(-Self.gap) { $0 + $1 + Self.gap }, alignment: .leading)
                .padding(.horizontal, 20).padding(.bottom, 24)
                .frame(minWidth: space.size.width, minHeight: space.size.height, alignment: .topLeading)
            }
            .scrollBounceBehavior(.basedOnSize, axes: [.vertical, .horizontal])
            .modifier(OCArtifactScroll(place: place))
        }
        .task(id: table) {
            sort.reset()
            numeric = table.header.indices.map(table.isNumeric)
        }
        .onDisappear { sort.cancel() }
        .accessibilityIdentifier("artifacts.table")
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.title.bold()).foregroundStyle(palette.ink).accessibilityAddTraits(.isHeader)
            if tables.count > 1 {
                HStack(spacing: 6) {
                    ForEach(tables, id: \.self) { path in
                        Button { onSelect(path) } label: {
                            Text(verbatim: ((path as NSString).lastPathComponent as NSString).deletingPathExtension)
                                .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                                .padding(.horizontal, 16).frame(minHeight: 44)
                                .background(path == selected ? palette.hover : .clear, in: .capsule)
                                .contentShape(.capsule)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(path == selected ? .isSelected : [])
                    }
                }
            }
        }
        .padding(.top, 20).padding(.bottom, 8)
    }

    private func names(_ widths: [CGFloat]) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(table.header.indices, id: \.self) { column in
                let sorting = sort.pending?.column == column
                let order = sort.order
                Button { sort.select(column, numeric: isNumeric(column), in: table) } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: table.header[column]).lineLimit(2)
                        if sorting {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                        } else if let order, order.column == column {
                            Image(systemName: order.ascending ? "arrow.up" : "arrow.down").imageScale(.small)
                        }
                    }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(palette.muted)
                    .multilineTextAlignment(isNumeric(column) ? .trailing : .leading)
                    .cell(widths[column], height: 44, trailing: isNumeric(column))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sort by \(table.header[column])")
                .accessibilityValue(sorting ? "Sorting" : order?.column == column ? (order?.ascending == true ? "Ascending" : "Descending") : "")
            }
        }
        .background(palette.background)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
    }

    private func line(_ row: [String], _ widths: [CGFloat], weight: Font.Weight) -> some View {
        HStack(spacing: Self.gap) {
            ForEach(widths.indices, id: \.self) { column in
                let text = column < row.count ? row[column] : ""
                Text(verbatim: text)
                    .font(.callout.weight(weight)).monospacedDigit().foregroundStyle(palette.ink)
                    .multilineTextAlignment(isNumeric(column) ? .trailing : .leading)
                    .lineLimit(3).textSelection(.enabled)
                    .cell(widths[column], height: rowHeight, trailing: isNumeric(column))
                    .modifier(OCCommentable(part: part(text, row: row, column: column), gap: 2))
            }
        }
        .accessibilityElement(children: comments?.picking == true ? .contain : .combine)
    }

    private func part(_ text: String, row: [String], column: Int) -> OCArtifactPart {
        let name = column == 0 ? "" : row.first ?? "", header = table.header[column]
        // Sorting moves a row, so its own words find it again.
        return .init(kind: .cell, quote: text, place: OCArtifactPart.cell(row: name, column: header), path: selected,
                     anchor: "cell \(column) " + row.joined(separator: "\u{1F}"))
    }

    private func isNumeric(_ column: Int) -> Bool { numeric.indices.contains(column) && numeric[column] }

    /// Columns fit their text. When there is room the first one takes the rest, and when there is not it gives some up.
    private func widths(in available: CGFloat) -> [CGFloat] {
        var widths: [CGFloat] = table.header.indices.map { column in
            let cells = table.rows.prefix(200).map { $0[column].count } + [table.total?[column].count ?? 0]
            let longest = max(cells.max() ?? 0, table.header[column].count + 2)
            return min(max(CGFloat(longest) * letter + 2, 46), 280)
        }
        let spare = available - widths.reduce(-Self.gap) { $0 + $1 + Self.gap }
        if let first = widths.first { widths[0] = max(first + spare, min(first, 96)) }
        return widths
    }
}

private extension View {
    func cell(_ width: CGFloat, height: CGFloat, trailing: Bool) -> some View {
        frame(width: width, alignment: trailing ? .trailing : .leading)
            .frame(minHeight: height)
            .contentShape(.rect)
    }
}

import SwiftUI
import Synchronization

/// The line someone reads in a long page. A distance from the page's start would point at other words
/// as soon as anything above changes its height.
struct OCReadingPlace: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        let row: String
        /// The row stands for several messages, and `row` is one of them.
        var group = false
        /// A paragraph, picture or table in the row.
        var part: String?
        /// How far the page's top edge is below the start of the row or part. Negative when it starts further down.
        let offset: CGFloat
        let height: CGFloat

        /// Where the top edge belongs now. Only another width puts other words in each line, so only then is it a share.
        func top(in frame: CGRect, reflowed: Bool) -> CGFloat {
            if offset <= 0 || height <= 0 { return frame.minY + offset }
            if offset >= height { return frame.maxY + offset - height }
            return frame.minY + (reflowed || offset > frame.height ? offset / height * frame.height : offset)
        }
    }

    /// The line at the top edge first, then what else was near it, in case that line is folded or deleted:
    /// what is below it, and only after that what was above.
    let lines: [Line]
    let width: CGFloat
    var row: String? { lines.first?.row }
    /// The message that row belongs to. A card below a message is named after both.
    var message: String? { messages.first }
    /// The messages of all lines, the one being read first.
    var messages: [String] {
        lines.map { String($0.row.prefix { $0 != " " }) }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}

/// Where the rows of a long page are. A plain object, so nothing on screen is drawn again for it.
@MainActor
final class OCReadingRows {
    nonisolated static let rowSpace = "reading row"

    @MainActor final class Row {
        fileprivate(set) var ids: [String] = []
        fileprivate(set) var group = false
        fileprivate(set) var frame = CGRect.zero
        private var texts: [String: (owner: UUID, frame: CGRect, parts: OCReadingParts)] = [:]
        fileprivate weak var page: OCReadingRows?

        /// `frame` is measured within the row, so it stays the same while only what is above the row changes.
        func place(_ text: String, _ frame: CGRect, parts: OCReadingParts, owner: UUID) {
            texts[text] = (owner, frame, parts)
            page?.changed?()
        }

        /// The same text has its paragraphs at other places now.
        func moved() { page?.changed?() }

        func remove(_ text: String, owner: UUID) {
            guard texts[text]?.owner == owner else { return }
            texts[text] = nil
            // A folded text goes after the rows have moved.
            page?.changed?()
        }

        /// What is in its texts, from top to bottom.
        fileprivate var parts: [(id: String, frame: CGRect)] {
            texts.values.flatMap { text in
                text.parts.all.filter { $0.height > 0 }.map {
                    ($0.id, CGRect(x: text.frame.minX, y: frame.minY + text.frame.minY + $0.y, width: text.frame.width, height: $0.height))
                }
            }.sorted { $0.1.minY < $1.1.minY }
        }
    }

    private struct Key: Hashable {
        let id: String
        let group: Bool
    }

    private var rows: [Key: Row] = [:]
    /// Called for each row or part that moved, after the page was laid out and before it is drawn.
    var changed: (() -> Void)?

    func place(_ row: Row, ids: [String], group: Bool, _ frame: CGRect) {
        if row.ids != ids || row.group != group || row.page !== self {
            forget(row)
            (row.ids, row.group, row.page) = (ids, group, self)
            for id in ids { rows[.init(id: id, group: group)] = row }
        }
        row.frame = frame
        changed?()
    }

    func remove(_ row: Row) {
        forget(row)
        row.page = nil
    }

    private func forget(_ row: Row) {
        for id in row.ids where rows[.init(id: id, group: row.group)] === row { rows[.init(id: id, group: row.group)] = nil }
    }

    /// The line at `top`, a distance from the start of the page.
    func line(at top: CGFloat, viewport: CGFloat, width: CGFloat) -> OCReadingPlace? {
        var seen = Set<ObjectIdentifier>()
        let placed = rows.values.filter { $0.frame.height > 0 && seen.insert(ObjectIdentifier($0)).inserted }
            .sorted { $0.frame.minY < $1.frame.minY }
        // Half a point is only rounding.
        guard let index = placed.firstIndex(where: { $0.frame.maxY > top + 0.5 }) ?? placed.indices.last,
              let id = placed[index].ids.first else { return nil }
        func whole(_ row: Row, _ id: String) -> OCReadingPlace.Line {
            .init(row: id, group: row.group, offset: top - row.frame.minY, height: row.frame.height)
        }
        let row = placed[index]
        func line(_ part: (id: String, frame: CGRect)) -> OCReadingPlace.Line {
            .init(row: id, group: row.group, part: part.id, offset: top - part.frame.minY, height: part.frame.height)
        }
        // Also when the edge is in the space above a row: its words are what is being read, and they can fold away in it.
        let parts = row.parts
        // Those below the screen too: a keyboard can cover them now and be gone when the ones above fold.
        let next = parts.filter { $0.frame.maxY > top + 0.5 }.prefix(12)
        let shows = next.first.map { $0.frame.minY < top + viewport } == true
        let above = (parts.last { $0.frame.maxY <= top + 0.5 }.map { [line($0)] } ?? []) + [whole(row, id)]
        let below = placed[(index + 1)...].prefix(12).compactMap { next in next.ids.first.map { whole(next, $0) } }
        // Without a line of its own at the edge, the row is what is being read.
        return .init(lines: shows ? next.map(line) + below + above : above + below, width: width)
    }

    /// How far down the page has to be scrolled to read on at the same line. Nil when nothing of it is there.
    /// What the screen shows comes first. A keyboard can have covered the rest since the line was chosen.
    func top(of place: OCReadingPlace, viewport: CGFloat, width: CGFloat) -> CGFloat? {
        let shown = place.lines.filter { -$0.offset < viewport }, hidden = place.lines.filter { -$0.offset >= viewport }
        let reflowed = abs(place.width - width) >= 1
        var folded: CGFloat?
        for (index, line) in (shown + hidden).enumerated() {
            if index >= shown.count, let folded { return folded }
            guard let row = rows[.init(id: line.row, group: line.group)] ?? rows[.init(id: line.row, group: !line.group)],
                  row.frame.height > 0 else { continue }
            var bounds = row.frame
            if let part = line.part {
                guard let found = row.parts.first(where: { $0.id == part }) else { continue }
                bounds = found.frame
            } else if line.offset > bounds.height, !reflowed || place.lines.contains(where: { $0.row == line.row && $0.part != nil }) {
                // The row still stands for this message, but what was read in it has gone. What else was on screen comes first.
                folded = folded ?? line.top(in: bounds, reflowed: reflowed)
                continue
            }
            return line.top(in: bounds, reflowed: reflowed)
        }
        return folded
    }

    func holds(_ id: String) -> Bool {
        rows[.init(id: id, group: false)] != nil || rows[.init(id: id, group: true)] != nil
    }
}

extension EnvironmentValues {
    @Entry var ocReadingRow: OCReadingRows.Row?
}

/// Something over the whole screen, like a picture, takes a page away and brings it back without measuring it again.
@MainActor private final class OCLastFrame { var frame: CGRect? }

private struct OCReadingRowMark: ViewModifier {
    let ids: [String]
    let group: Bool
    let rows: OCReadingRows
    let space: String
    @State private var row = OCReadingRows.Row()
    @State private var last = OCLastFrame()

    private struct Measurement: Equatable {
        let frame: CGRect
        let ids: [String]
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Measurement.self) { [space, ids] proxy in
                Measurement(frame: proxy.frame(in: .named(space)), ids: ids)
            } action: {
                last.frame = $0.frame
                rows.place(row, ids: $0.ids, group: group, $0.frame)
            }
            .onAppear { if let frame = last.frame { rows.place(row, ids: ids, group: group, frame) } }
            .onDisappear { rows.remove(row) }
    }
}

/// The paragraphs, pictures and tables of one text. A layout can run away from the main thread.
final class OCReadingParts: Sendable {
    struct Part: Equatable, Sendable {
        let id: String
        let y: CGFloat
        let height: CGFloat
    }

    private let parts: Mutex<[Part]>

    init(_ parts: [Part] = []) { self.parts = Mutex(parts) }

    var all: [Part] {
        get { parts.withLock { $0 } }
        set { parts.withLock { $0 = newValue } }
    }
}

/// A leading `VStack` that notes where each part is while it places them. Measuring each part on its own
/// would cost something for every part on every scroll.
struct OCReadingStack: Layout {
    struct ID: LayoutValueKey { static let defaultValue = "" }

    let spacing: CGFloat
    let parts: OCReadingParts
    private let stack: AnyLayout

    init(spacing: CGFloat, parts: OCReadingParts) {
        self.spacing = spacing
        self.parts = parts
        stack = AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
    }

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .vertical
        return properties
    }

    func makeCache(subviews: Subviews) -> AnyLayout.Cache { stack.makeCache(subviews: subviews) }

    func updateCache(_ cache: inout AnyLayout.Cache, subviews: Subviews) { stack.updateCache(&cache, subviews: subviews) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) -> CGSize {
        stack.sizeThatFits(proposal: proposal, subviews: subviews, cache: &cache)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout AnyLayout.Cache) {
        stack.placeSubviews(in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
        var y: CGFloat = 0
        parts.all = subviews.map { part in
            let height = part.sizeThatFits(.init(width: proposal.width, height: nil)).height
            defer { y += height + spacing }
            return .init(id: part[ID.self], y: y, height: height)
        }
    }

    func spacing(subviews: Subviews, cache: inout AnyLayout.Cache) -> ViewSpacing { stack.spacing(subviews: subviews, cache: &cache) }

    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                           cache: inout AnyLayout.Cache) -> CGFloat? {
        stack.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                           cache: inout AnyLayout.Cache) -> CGFloat? {
        stack.explicitAlignment(of: guide, in: bounds, proposal: proposal, subviews: subviews, cache: &cache)
    }
}

/// Tells the row where a text with several parts is in it.
private struct OCReadingTextMark: ViewModifier {
    let id: String
    let parts: OCReadingParts
    @Environment(\.ocReadingRow) private var row
    @State private var owner = UUID()
    @State private var last = OCLastFrame()

    func body(content: Content) -> some View {
        if let row {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(OCReadingRows.rowSpace)) } action: {
                    last.frame = $0
                    row.place(id, $0, parts: parts, owner: owner)
                }
                .onAppear { if let frame = last.frame { row.place(id, frame, parts: parts, owner: owner) } }
                .onDisappear { row.remove(id, owner: owner) }
        } else {
            content
        }
    }
}

/// A text drawn in one piece doesn't lay out its paragraphs one by one, so ask it where they are.
private struct OCReadingPlainTextMark: ViewModifier {
    let text: String
    let key: String
    let parts: OCReadingParts
    @Environment(\.ocReadingRow) private var row

    func body(content: Content) -> some View {
        // A few lines are all on screen together.
        if let row, text.utf8.count > 200 {
            content
                .overlayPreferenceValue(Text.LayoutKey.self) { texts in
                    GeometryReader { area in
                        Color.clear.onChange(of: paragraphs(texts, in: area), initial: true) { _, paragraphs in
                            parts.all = paragraphs
                            row.moved()
                        }
                    }
                }
                .ocReadingText(key, parts: parts)
        } else {
            content
        }
    }

    private func paragraphs(_ texts: [Text.LayoutKey.AnchoredLayout], in area: GeometryProxy) -> [OCReadingParts.Part] {
        var parts: [OCReadingParts.Part] = []
        for (index, text) in texts.enumerated() {
            let origin = area[text.origin].y
            for (number, lines) in text.layout.paragraphs.enumerated() {
                guard let first = lines.first?.typographicBounds.rect, let last = lines.last?.typographicBounds.rect else { continue }
                parts.append(.init(id: "\(key).\(index).\(number)", y: origin + first.minY, height: last.maxY - first.minY))
            }
        }
        return parts
    }
}

extension View {
    /// A row that a reader can come back to. `space` is the coordinate space of the whole page.
    func ocReadingRow(_ ids: [String], group: Bool = false, in rows: OCReadingRows, space: String = OCOpenedPart.space) -> some View {
        modifier(OCReadingRowMark(ids: ids, group: group, rows: rows, space: space))
    }

    /// Lets a row know the texts in it. The row's own place is measured elsewhere.
    func ocReadingTexts(in row: OCReadingRows.Row) -> some View {
        coordinateSpace(.named(OCReadingRows.rowSpace)).environment(\.ocReadingRow, row)
    }

    /// Outside a row this does nothing.
    func ocReadingText(_ id: String, parts: OCReadingParts) -> some View { modifier(OCReadingTextMark(id: id, parts: parts)) }

    func ocReadingPlainText(_ text: String, key: String, parts: OCReadingParts) -> some View {
        modifier(OCReadingPlainTextMark(text: text, key: key, parts: parts))
    }
}

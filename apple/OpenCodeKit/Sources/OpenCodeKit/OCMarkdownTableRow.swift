import SwiftUI

/// Only materialized rows have scrollers. They follow the last sideways
/// gesture on the table without putting ScrollPosition in an observable model.
@MainActor @Observable
final class OCMarkdownTablePan {
    private(set) var offset: CGFloat = 0
    @ObservationIgnored private var driver: Int?

    func begin(_ row: Int) { driver = row }

    func end(_ row: Int) {
        if driver == row { driver = nil }
    }

    func move(to x: CGFloat, limit: CGFloat, from row: Int) {
        guard driver == row else { return }
        let next = min(limit, max(0, x))
        if abs(offset - next) >= 0.5 { offset = next }
    }
}

@MainActor
final class OCMarkdownTablePans {
    private var tables: [String: OCMarkdownTablePan] = [:]

    func table(_ anchor: String) -> OCMarkdownTablePan {
        if let existing = tables[anchor] { return existing }
        let pan = OCMarkdownTablePan()
        tables[anchor] = pan
        return pan
    }
}

/// A large table contributes its header and each body row to the document's
/// vertical lazy stack. A row styles only its own cells.
struct OCMarkdownTableRow: View {
    let table: OCMarkdownLayout.Table
    let bodyIndex: Int?
    let width: CGFloat
    let open: Bool
    let pan: OCMarkdownTablePan

    @Environment(\.duetPalette) private var palette
    @ScaledMetric(relativeTo: .callout) private var letter = 8.0
    @ScaledMetric(relativeTo: .callout) private var narrowest = 96.0
    @ScaledMetric(relativeTo: .callout) private var widest = 300.0
    @State private var position = ScrollPosition()
    @State private var dragging = false
    @State private var cache = Cache()
    private var rowID: Int { bodyIndex ?? -1 }

    @MainActor private final class Cache {
        private var raw: [String]?
        private var cells: [OCTranscriptTable.Styled.Cell] = []

        func styled(_ words: [String]) -> [OCTranscriptTable.Styled.Cell] {
            if raw != words {
                raw = words
                cells = words.map { .init($0, files: false) }
            }
            return cells
        }
    }

    var body: some View {
        let widths = OCTableLayout.widths(
            table.columnLengths.enumerated().map { column, length in
                max(1, CGFloat(length) * letter) + (open && column == 0 ? 12 : 24)
            },
            space: width, narrowest: narrowest, widest: widest
        )
        let needed = widths.reduce(0, +)
        let limit = max(0, needed - width)
        let header = bodyIndex == nil
        let last = bodyIndex == table.source.rows.indices.last
        let corners = UnevenRoundedRectangle(topLeadingRadius: header ? 13 : 0, bottomLeadingRadius: last ? 13 : 0,
                                             bottomTrailingRadius: last ? 13 : 0, topTrailingRadius: header ? 13 : 0)
        let cells = row(widths)
        Group {
            if limit > 0.5 {
                ScrollView(.horizontal) { cells }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .scrollPosition($position)
                    .ocSidewaysScroll()
                    .onScrollPhaseChange { _, phase in
                        let moving = phase == .tracking || phase == .interacting || phase == .decelerating
                        guard moving != dragging else { return }
                        dragging = moving
                        if moving {
                            pan.begin(rowID)
                        } else {
                            pan.end(rowID)
                            position.scrollTo(x: min(limit, pan.offset))
                        }
                    }
                    .onScrollGeometryChange(for: CGFloat.self) {
                        $0.contentOffset.x + $0.contentInsets.leading
                    } action: { _, x in
                        if dragging { pan.move(to: x, limit: limit, from: rowID) }
                    }
                    .onChange(of: min(limit, pan.offset), initial: true) { _, x in
                        if !dragging { position.scrollTo(x: x) }
                    }
                    .onDisappear {
                        dragging = false
                        pan.end(rowID)
                    }
            } else {
                cells
            }
        }
        .frame(maxWidth: min(width, needed), alignment: .leading)
        .background(header && !open ? palette.subtle : Color.clear)
        .overlay(alignment: .bottom) {
            if !last || !open { palette.border.frame(height: 1).allowsHitTesting(false) }
        }
        .overlay(alignment: .top) {
            if header && !open { palette.border.frame(height: 1).allowsHitTesting(false) }
        }
        .overlay(alignment: .leading) {
            if !open { palette.border.frame(width: 1).allowsHitTesting(false) }
        }
        .overlay(alignment: .trailing) {
            if !open { palette.border.frame(width: 1).allowsHitTesting(false) }
        }
        .clipShape(open ? UnevenRoundedRectangle() : corners)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(header ? Text("Table") : Text(""))
    }

    private func row(_ widths: [CGFloat]) -> some View {
        let header = table.source.header
        let raw = bodyIndex.map { table.source.rows[$0] } ?? header
        let cells = cache.styled(raw)
        return HStack(alignment: .top, spacing: 0) {
            ForEach(cells.indices, id: \.self) { column in
                let cell = cells[column]
                let side = table.source.sides[column]
                let text = OCReplyWords(words: cell.words)
                    .font(.callout)
                    .multilineTextAlignment(side == .trailing ? .trailing : side == .center ? .center : .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, open && column == 0 ? 0 : 12).padding(.trailing, 12).padding(.vertical, 9)
                    .frame(width: widths[column], alignment: side == .trailing ? .trailing : side == .center ? .center : .leading)
                if bodyIndex == nil {
                    text.fontWeight(.semibold)
                        .foregroundStyle(open ? AnyShapeStyle(palette.muted) : AnyShapeStyle(.foreground))
                        .accessibilityAddTraits(.isHeader)
                } else {
                    text.accessibilityElement(children: cell.hasLink ? .contain : .ignore)
                        .accessibilityLabel(Text(verbatim: [table.headerLabels[column], cell.plain].filter { !$0.isEmpty }.joined(separator: ": ")))
                        .accessibilityAddTraits(cell.hasLink ? [] : .isStaticText)
                }
            }
        }
        .textSelection(.enabled)
    }
}

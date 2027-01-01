import Charts
import SwiftUI

/// A chart or flow diagram in a reply.
struct OCVisual: View {
    let visual: OCMermaid
    let source: String
    let key: String
    @Environment(\.duetPalette) private var palette

    private var title: String? {
        switch visual {
        case .chart(let chart): chart.title
        case .flow(let flow): flow.title
        }
    }

    nonisolated static func edgePath(_ points: [CGPoint]) -> Path {
        Path { path in
            guard let first = points.first, let last = points.last else { return }
            path.move(to: first)
            for index in points.indices.dropFirst().dropLast() {
                let (prev, corner, next) = (points[index - 1], points[index], points[index + 1])
                let radius = min(5, hypot(corner.x - prev.x, corner.y - prev.y) / 2,
                                 hypot(next.x - corner.x, next.y - corner.y) / 2)
                if radius > 0 { path.addArc(tangent1End: corner, tangent2End: next, radius: radius) }
                else { path.addLine(to: corner) }
            }
            path.addLine(to: last)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title, !title.isEmpty {
                Text(verbatim: title).font(.headline).foregroundStyle(palette.ink).accessibilityAddTraits(.isHeader)
            }
            switch visual {
            case .chart(let chart):
                if chart.isRows { OCChartRows(chart: chart) } else { OCChartColumns(chart: chart) }
            case .flow(let flow):
                OCFlowView(flow: flow)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(palette.border, lineWidth: 1))
        .contextMenu {
            Button("Copy as text", systemImage: "doc.on.doc") { copyOCTranscriptText(source) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message.visual." + key)
    }
}

/// Stands in for a chart or diagram until the reply has finished writing it.
struct OCVisualDrawing: View {
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Drawing…")
        }
        .font(.subheadline).foregroundStyle(palette.muted)
        .frame(maxWidth: .infinity, minHeight: 72)
        .background(palette.surface, in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(palette.border, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }
}

/// Columns and lines. A tap picks one place, and the sentence below reads it out.
private struct OCChartColumns: View {
    let chart: OCChartData
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @State private var picked: Int?

    private var single: Bool { chart.series.count == 1 }
    private var place: Int { picked.flatMap { chart.labels.indices.contains($0) ? $0 : nil } ?? chart.highest }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !single { legend }
            Chart {
                ForEach(chart.series.indices, id: \.self) { row in
                    ForEach(chart.labels.indices, id: \.self) { mark(row, $0) }
                }
                if !single || chart.series[0].line {
                    RuleMark(x: .value("Place", String(place)))
                        .foregroundStyle(palette.faint)
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .zIndex(-1)
                        .accessibilityHidden(true)
                }
            }
            .chartLegend(.hidden)
            .chartXScale(domain: chart.labels.indices.map(String.init))
            .chartXAxis {
                AxisMarks(values: named) { value in
                    AxisValueLabel {
                        if let text = value.as(String.self), let index = Int(text) {
                            Text(verbatim: chart.labels[index]).font(.caption).foregroundStyle(palette.muted).lineLimit(1)
                        }
                    }
                }
            }
            .chartYAxis {
                // Columns carry their own numbers when there is room for them.
                if !numbered {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine().foregroundStyle(palette.border)
                        AxisValueLabel().font(.caption).foregroundStyle(palette.muted)
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { area in
                    Color.clear.contentShape(.rect)
                        .onTapGesture { point in
                            guard let plot = proxy.plotFrame else { return }
                            let x = point.x - area[plot].minX
                            if let text = proxy.value(atX: x, as: String.self), let index = Int(text) { picked = index }
                        }
                        .accessibilityHidden(true)
                }
            }
            // Larger labels would run into each other. The chosen value stands below at full size.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(height: 190)
            Divider()
            Text(verbatim: chart.sentence(place))
                .font(.subheadline).foregroundStyle(palette.ink)
                .contentTransition(.numericText())
                .accessibilityIdentifier("message.visual.picked")
        }
    }

    private var numbered: Bool { single && !chart.series[0].line && chart.labels.count <= 8 }

    /// Every label when they fit, otherwise evenly spaced ones.
    private var named: [String] {
        let longest = chart.labels.map(\.count).max() ?? 0
        let room = longest <= 3 ? 12 : longest <= 6 ? 7 : 4
        let step = (chart.labels.count + room - 1) / room
        return stride(from: 0, to: chart.labels.count, by: max(1, step)).map(String.init)
    }

    @ChartContentBuilder private func mark(_ row: Int, _ index: Int) -> some ChartContent {
        let series = chart.series[row]
        let name = series.name.isEmpty ? chart.unit ?? "Value" : series.name
        let color = single ? palette.accent : Self.colors(scheme)[row]
        if series.line {
            LineMark(x: .value("Place", String(index)), y: .value(name, series.values[index]),
                     series: .value("Series", String(row)))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .accessibilityLabel(chart.labels[index])
            if index == place {
                PointMark(x: .value("Place", String(index)), y: .value(name, series.values[index]))
                    .foregroundStyle(color).symbolSize(60).accessibilityHidden(true)
            }
        } else {
            BarMark(x: .value("Place", String(index)), y: .value(name, series.values[index]), width: .ratio(0.62))
                .position(by: .value("Series", String(row)))
                .foregroundStyle(single && index != place ? palette.accent.opacity(0.35) : color)
                .clipShape(.rect(topLeadingRadius: 4, topTrailingRadius: 4))
                .annotation(position: .top, spacing: 4) {
                    if numbered {
                        Text(OCChartData.number(series.values[index]))
                            .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(palette.ink)
                    }
                }
                .accessibilityLabel(chart.labels[index])
        }
    }

    private var legend: some View {
        HStack(spacing: 14) {
            ForEach(chart.series.indices, id: \.self) { row in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(Self.colors(scheme)[row]).frame(width: 12, height: 8)
                    Text(verbatim: chart.series[row].name).font(.caption).foregroundStyle(palette.muted)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// Blue, orange and aqua, chosen to stay apart for people who see color differently.
    private static func colors(_ scheme: ColorScheme) -> [Color] {
        (scheme == .dark ? [0x338CED, 0xE76624, 0x00A888] : [0x257DE0, 0xF47230, 0x00B894]).map { Color(duetHex: $0) }
    }
}

/// Shares and long names: a line of words, a bar and a number for each.
private struct OCChartRows: View {
    let chart: OCChartData
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let values = chart.series[0].values
        let whole = chart.isShare ? values.reduce(0, +) : values.max() ?? 1
        VStack(alignment: .leading, spacing: 11) {
            ForEach(chart.labels.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(verbatim: chart.labels[index]).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(verbatim: number(values[index], whole)).monospacedDigit().fontWeight(.semibold)
                    }
                    .font(.subheadline).foregroundStyle(palette.ink)
                    GeometryReader { area in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.subtle)
                            Capsule().fill(palette.accent.opacity(index == chart.highest ? 1 : 0.5))
                                .frame(width: whole > 0 ? max(3, area.size.width * values[index] / whole) : 0)
                        }
                    }
                    .frame(height: 8)
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
            }
            if !chart.isShare, let unit = chart.unit {
                Text(verbatim: unit).font(.caption).foregroundStyle(palette.muted)
            }
        }
    }

    private func number(_ value: Double, _ whole: Double) -> String {
        let plain = OCChartData.number(value)
        guard chart.isShare, whole > 0 else { return plain }
        let share = (value / whole).formatted(.percent.precision(.fractionLength(0)))
        // Values that already add up to 100 are the percentages.
        return abs(whole - 100) < 0.5 ? share : plain + " · " + share
    }
}

private struct OCFlowView: View {
    let flow: OCFlowchart
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var width: CGFloat = 0

    private static let padding = CGSize(width: 14, height: 11)

    var body: some View {
        let layout = arranged
        // A little smaller is easier to read than a diagram that has to be scrolled.
        let scale = width > 0 ? min(max(width / (layout.size.width + 2), 0.8), 1) : 1
        ScrollView(.horizontal, showsIndicators: layout.size.width * scale > width) {
            ZStack(alignment: .topLeading) {
                ForEach(flow.edges.indices, id: \.self) { edge(flow.edges[$0], layout.lines[$0]) }
                ForEach(flow.nodes.indices, id: \.self) { node(flow.nodes[$0], layout.frames[$0]) }
                ForEach(flow.edges.indices, id: \.self) { label($0, layout) }
            }
            .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
            .padding(1)
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: (layout.size.width + 2) * scale, height: (layout.size.height + 2) * scale, alignment: .topLeading)
            .frame(minWidth: width)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(flow.title ?? "Diagram")
        .accessibilityValue(flow.spoken)
    }

    /// From left to right when the diagram asks for it and there is room, otherwise from top to bottom.
    private var arranged: OCFlowLayout {
        let nodes = flow.nodes.map { node in
            let words = Self.measure(node.text, .subheadline, width: 150)
            return CGSize(width: max(56, words.width + 2 * Self.padding.width), height: words.height + 2 * Self.padding.height)
        }
        let labels = flow.edges.map { $0.label.isEmpty ? .zero : Self.measure($0.label, .footnote, width: 120) }
        if flow.sideways {
            let wide = OCFlowLayout(flow, nodes: nodes, labels: labels, sideways: true)
            if wide.size.width <= width { return wide }
        }
        return OCFlowLayout(flow, nodes: nodes, labels: labels, sideways: false)
    }

    private static func measure(_ text: String, _ style: OCPlatformFont.TextStyle, width: CGFloat) -> CGSize {
        let box = (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: OCPlatformFont.preferredFont(forTextStyle: style)], context: nil)
        // A little more than measured, so the drawn words never wrap differently.
        return CGSize(width: box.width.rounded(.up) + 4, height: box.height.rounded(.up) + 2)
    }

    private func node(_ node: OCFlowchart.Node, _ frame: CGRect) -> some View {
        Text(verbatim: node.text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .foregroundStyle(node.decision ? palette.accentInk : palette.ink)
            .frame(width: frame.width - 2 * Self.padding.width + 4, height: frame.height)
            .frame(width: frame.width, height: frame.height)
            .background(node.decision ? palette.accentSoft : palette.subtle, in: .rect(cornerRadius: 12))
            .offset(x: frame.minX, y: frame.minY)
    }

    private func edge(_ edge: OCFlowchart.Edge, _ line: OCFlowLayout.Line) -> some View {
        ZStack(alignment: .topLeading) {
            OCVisual.edgePath(line.points)
                .stroke(palette.faint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round,
                                                          dash: edge.dashed ? [4, 4] : []))
            if edge.arrow { head(line.points.suffix(2)) }
            if edge.backArrow { head(line.points.prefix(2).reversed()) }
        }
    }

    private func head(_ points: some Sequence<CGPoint>) -> some View {
        let points = Array(points)
        return Path { path in
            guard points.count == 2 else { return }
            let (from, tip) = (points[0], points[1])
            let angle = atan2(tip.y - from.y, tip.x - from.x)
            for side in [-0.5, 0.5] {
                path.move(to: tip)
                path.addLine(to: CGPoint(x: tip.x - 7 * cos(angle + side), y: tip.y - 7 * sin(angle + side)))
            }
        }
        .stroke(palette.faint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
    }

    @ViewBuilder private func label(_ index: Int, _ layout: OCFlowLayout) -> some View {
        let edge = flow.edges[index]
        if !edge.label.isEmpty {
            let size = Self.measure(edge.label, .footnote, width: 120)
            let place = layout.lines[index].label
            Text(verbatim: edge.label)
                .font(.footnote).foregroundStyle(palette.muted)
                .frame(width: size.width, height: size.height)
                .background(palette.surface)
                .offset(x: place.x - size.width / 2, y: place.y - size.height / 2)
        }
    }
}

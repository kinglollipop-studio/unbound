import Charts
import SwiftUI

/// Fixed light and dark shades per provider hue, matching the approved design.
enum OCUsagePalette {
    static func color(_ color: OCUsageColor, scheme: ColorScheme) -> Color {
        let pair: (day: [UInt32], night: [UInt32]) = switch color.hue {
        case .blue: ([0x1B54A8, 0x4A86E8, 0x98BFF8, 0xC6DCFC], [0x4478DD, 0x86B0FF, 0xC6DAFF, 0xDDEAFF])
        case .terracotta: ([0xB8552F, 0xEB9C78, 0xF4C5AE, 0xFADFD2], [0xD4714A, 0xF6BDA0, 0xFAD8C7, 0xFCE8DE])
        case .teal: ([0x1F7F69, 0x5CC7AF, 0x9ADFD0, 0xC4EEE5], [0x33A78C, 0x86E0CB, 0xB5EFE1, 0xD4F6EE])
        case .amber: ([0x96690A, 0xD9A93A, 0xEACA7D, 0xF4E0AE], [0xCC9A2E, 0xF0CD77, 0xF7E0A8, 0xFBECCB])
        case .purple: ([0x6A57C7, 0xA99AF0, 0xCBC2F6, 0xE1DCFA], [0x8F7EEA, 0xC5BAFF, 0xDFD8FF, 0xEEEBFF])
        case .rose: ([0xB5446E, 0xDE7FA2, 0xF0B2C9, 0xF7D3E0], [0xD96892, 0xF09BB9, 0xF8C4D7, 0xFBDCE8])
        case .green: ([0x2C7A40, 0x60B074, 0x9FD4AC, 0xC9E8D0], [0x46A15D, 0x7FD494, 0xB3E6BF, 0xD3F2DA])
        case .slate: ([0x5E6672, 0x9199A6, 0xBDC3CC, 0xD8DCE2], [0x8B93A1, 0xB5BCC8, 0xD5DAE2, 0xE6E9EE])
        }
        let shades = scheme == .dark ? pair.night : pair.day
        return Color(duetHex: shades[min(max(color.shade, 0), shades.count - 1)])
    }
}

/// Stacked usage bars over a period. Tap or drag to inspect one day; tap again, or anywhere else on the page, to clear.
struct OCUsageChart: View {
    let snapshot: OCUsageSnapshot
    @Binding var selectedDays: [OCUsageDay]?
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chartWidth: CGFloat = 0
    #if os(macOS)
    @State private var scrubbing = false
    @GestureState private var dragging = false
    #endif

    private var barWidth: MarkDimension {
        guard chartWidth > 0, !snapshot.buckets.isEmpty else { return .ratio(0.72) }
        return .fixed(min(24, max(2, max(chartWidth - 44, 1) / CGFloat(snapshot.buckets.count) * 0.72)))
    }

    var body: some View {
        Group {
            if snapshot.buckets.isEmpty { emptyChart } else { chart }
        }
        // Keep axis labels from colliding at huge text sizes; the full total stands above.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(height: 184)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { chartWidth = $0 }
        #if os(macOS)
        .onChange(of: dragging) { _, active in if !active { scrubbing = false } }
        #endif
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(snapshot.unit == .cost ? String(localized: "API cost over time") : String(localized: "Tokens over time"))
        .accessibilityValue(spokenSelection)
        .accessibilityHint(snapshot.buckets.isEmpty ? "" : snapshot.selectedBucket == nil
                           ? String(localized: "Swipe up or down to inspect a day")
                           : String(localized: "Double-tap to show the whole period"))
        .accessibilityAdjustableAction(stepSelection)
        .accessibilityAction { selectedDays = nil }
    }

    private var chart: some View {
        let ticks: [Double] = snapshot.hasChartData ? [0, snapshot.axisStep, snapshot.axisTop] : [0]
        let width = barWidth
        let labeled = snapshot.labeledBucketIndices(largeText: textSize > .xLarge)
        return Chart { ForEach(snapshot.buckets) { marks(for: $0, width: width) } }
            .chartLegend(.hidden)
            .chartXScale(domain: snapshot.buckets.indices.map(String.init))
            .chartYScale(domain: 0...snapshot.axisTop)
            .chartXAxis {
                AxisMarks(values: labeled.map(String.init)) { value in
                    // Charts can ask for a label on every bar, not only on the values above.
                    if let text = value.as(String.self), let index = Int(text), labeled.contains(index) {
                        let selected = index == snapshot.selectedBucket
                        let collision: AxisValueLabelCollisionResolution = snapshot.selectedBucket == nil
                            ? .automatic : .greedy(priority: selected ? 1 : 0, minimumSpacing: 4)
                        AxisValueLabel(collisionResolution: collision) {
                            let label = Text(verbatim: snapshot.axisLabel(index)).lineLimit(1)
                            if selected {
                                label.font(.caption.bold()).foregroundStyle(palette.surface)
                                    .padding(.horizontal, 5)
                                    .background(palette.ink, in: RoundedRectangle(cornerRadius: 3))
                            } else {
                                label.font(.caption).foregroundStyle(palette.muted)
                            }
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: ticks) { value in
                    AxisGridLine().foregroundStyle(palette.border)
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text(verbatim: yAxisLabel(number)).font(.caption).foregroundStyle(palette.muted).monospacedDigit()
                        }
                    }
                }
            }
            .chartOverlay { proxy in
                GeometryReader { area in
                    Color.clear.contentShape(.rect)
                        .onTapGesture { point in
                            guard let index = bucketIndex(at: point.x, proxy: proxy, area: area) else { return }
                            let days = snapshot.buckets[index].days
                            selectedDays = selectedDays == days ? nil : days
                        }
                        #if os(iOS)
                        .gesture(OCSidewaysPan { point in inspect(at: point.x, proxy: proxy, area: area) })
                        #else
                        .simultaneousGesture(
                            DragGesture(minimumDistance: 8)
                                .updating($dragging) { _, state, _ in state = true }
                                .onChanged { value in
                                    if !scrubbing {
                                        guard abs(value.translation.width) > abs(value.translation.height) else { return }
                                        scrubbing = true
                                    }
                                    inspect(at: value.location.x, proxy: proxy, area: area)
                                }
                                .onEnded { _ in scrubbing = false }
                        )
                        #endif
                        .overlay {
                            selectionGuide(proxy: proxy, area: area)
                                .allowsHitTesting(false).accessibilityHidden(true)
                                .transaction { $0.animation = nil }
                        }
                        .accessibilityHidden(true)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: snapshot.selectedBucket)
    }

    @ViewBuilder
    private func selectionGuide(proxy: ChartProxy, area: GeometryProxy) -> some View {
        if let index = snapshot.selectedBucket, let plotFrame = proxy.plotFrame,
           let x = proxy.position(forX: String(index)),
           let y = proxy.position(forY: snapshot.buckets[index].total) {
            let plot = area[plotFrame]
            let center = CGPoint(x: plot.minX + x, y: max(plot.minY + 5, plot.minY + y - 1.5))
            let start = plot.minY + 16, end = center.y - 9
            if start < end {
                Path { path in
                    path.move(to: CGPoint(x: center.x, y: start))
                    path.addLine(to: CGPoint(x: center.x, y: end))
                }
                .stroke(palette.muted, style: StrokeStyle(lineWidth: 1.2, dash: [2.3, 3.3]))
            }
            Circle().fill(palette.ink)
                .overlay { Circle().strokeBorder(palette.surface, lineWidth: 1.7) }
                .frame(width: 9.5, height: 9.5).position(center)
        }
    }

    private func inspect(at x: CGFloat, proxy: ChartProxy, area: GeometryProxy) {
        if let index = bucketIndex(at: x, proxy: proxy, area: area) { selectedDays = snapshot.buckets[index].days }
    }

    @ChartContentBuilder
    private func marks(for bucket: OCUsageSnapshot.Bucket, width: MarkDimension) -> some ChartContent {
        // The gap is cut from the top of each part, so a bar keeps its true height. A thin part gives up at most half.
        let gap = snapshot.axisTop / 160 * (snapshot.buckets.count > 20 ? 1 : 2)
        let dimmed = snapshot.selectedBucket != nil && snapshot.selectedBucket != bucket.id
        if bucket.segments.isEmpty {
            // Keeps empty calendar days visible on the X axis even in a period with no use.
            BarMark(x: .value("Period", String(bucket.id)), yStart: .value("Start", 0.0), yEnd: .value("End", 0.0), width: width)
                .foregroundStyle(Color.clear).accessibilityHidden(true)
        } else {
            ForEach(bucket.segments) { segment in
                let top = segment.id == bucket.segments.last?.id
                BarMark(x: .value("Period", String(bucket.id)), yStart: .value("Start", segment.start),
                        yEnd: .value("End", top ? segment.end : segment.end - min(gap, (segment.end - segment.start) / 2)), width: width)
                    .foregroundStyle(OCUsagePalette.color(segment.color, scheme: scheme).opacity(dimmed ? 0.32 : 1))
                    .clipShape(.rect(topLeadingRadius: top ? 4 : 1, bottomLeadingRadius: 1,
                                     bottomTrailingRadius: 1, topTrailingRadius: top ? 4 : 1))
                    .accessibilityHidden(true)
            }
        }
    }

    private var emptyChart: some View {
        VStack {
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Rectangle().fill(palette.border).frame(height: 1)
                Text(verbatim: "0").font(.caption).foregroundStyle(palette.muted).monospacedDigit()
            }
        }
        .padding(.bottom, 20)
    }

    private func yAxisLabel(_ value: Double) -> String {
        guard value > 0 else { return "0" }
        return snapshot.unit == .cost ? OCUsageFormat.axisMoney(value) : OCUsageFormat.amount(value, unit: .tokens)
    }

    private func bucketIndex(at locationX: CGFloat, proxy: ChartProxy, area: GeometryProxy) -> Int? {
        guard !snapshot.buckets.isEmpty, let plotFrame = proxy.plotFrame else { return nil }
        let frame = area[plotFrame]
        guard frame.width > 0 else { return nil }
        let clamped = min(max(locationX - frame.minX, 0), frame.width - 0.001)
        return min(max(Int(clamped / frame.width * CGFloat(snapshot.buckets.count)), 0), snapshot.buckets.count - 1)
    }

    private var spokenSelection: String {
        let range = snapshot.selectedBucket.map { snapshot.bucketLabel($0) } ?? snapshot.rangeLabel()
        let value = snapshot.selectedBucket.flatMap { snapshot.buckets.indices.contains($0) ? snapshot.buckets[$0].total : nil } ?? snapshot.activeTotal
        let amount = snapshot.unit == .cost
            ? String(localized: "\(OCUsageFormat.money(value)) at API prices")
            : String(localized: "\(OCUsageFormat.amount(value, unit: .tokens)) tokens")
        return "\(range), \(amount)"
    }

    private func stepSelection(_ direction: AccessibilityAdjustmentDirection) {
        guard !snapshot.buckets.isEmpty else { return }
        let index: Int?
        switch direction {
        case .increment: index = snapshot.selectedBucket.map { $0 + 1 < snapshot.buckets.count ? $0 + 1 : nil } ?? 0
        case .decrement: index = snapshot.selectedBucket.map { $0 > 0 ? $0 - 1 : nil } ?? (snapshot.buckets.count - 1)
        @unknown default: return
        }
        selectedDays = index.map { snapshot.buckets[$0].days }
    }
}

#if os(iOS)
/// Moves over the days. A drag gesture would hold on to every touch, and then the page can't be scrolled from the chart.
private struct OCSidewaysPan: UIGestureRecognizerRepresentable {
    let moved: (CGPoint) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let distance = pan.translation(in: nil)
            return abs(distance.x) > abs(distance.y)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard pan.state == .began || pan.state == .changed else { return }
        moved(context.converter.localLocation)
    }
}
#endif

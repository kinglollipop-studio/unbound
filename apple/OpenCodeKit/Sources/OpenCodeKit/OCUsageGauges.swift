import SwiftUI

/// One account's ring: what is left of its general limit, and whether it can be used now.
struct OCUsageGauge: Sendable, Equatable, Identifiable {
    enum Period: Sendable { case fiveHours, day, week, month }

    let id: String
    let name: String
    /// The limit in the ring: the weekly one, or else whichever is closest to stopping the account.
    let shown: OCPlanUsage.Window?
    /// The limit that stops the account now, even with room left in the one shown.
    let stop: OCPlanUsage.Window?
    let isStale: Bool

    init(id: String, name: String, windows: [OCPlanUsage.Window], isStale: Bool = false) {
        self.id = id
        self.name = name
        self.isStale = isStale
        // A limit for one model, such as "week:sonnet", doesn't stop the account.
        let general = windows.filter { !$0.id.contains(":") }
        // The account is back when the last reached limit resets, which nobody knows if one gives no time.
        let reached = general.filter(\.reached).max { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }
        let shown = general.first { $0.id == "week" } ?? reached ?? general.max { ($0.percent ?? 0) < ($1.percent ?? 0) }
        self.shown = shown
        stop = reached ?? shown.flatMap { ($0.percent ?? 0) >= 100 ? $0 : nil }
    }

    /// Whole percent, rounded up, so an account that still has room never says it's empty.
    var left: Int? {
        shown.map { $0.reached ? 0 : 100 - Int($0.percent ?? 0) }
    }

    /// Nil when the service only said that the plan is used up.
    var period: Period? { Self.period(shown) }

    private static func period(_ window: OCPlanUsage.Window?) -> Period? {
        switch window?.id {
        case "5h": .fiveHours
        case "day": .day
        case "week": .week
        case "month": .month
        default: nil
        }
    }

    /// When an empty account is back: the time today, the weekday this week, or else the date.
    func back(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String? {
        guard let date = stop?.resetsAt else { return nil }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(style.hour().minute()) }
        return date.formatted(date.timeIntervalSince(now) < 6 * 86_400 ? style.weekday(.abbreviated) : style.month(.abbreviated).day())
    }

    /// What VoiceOver reads for this account.
    func spoken(now: Date = .now) -> String {
        var parts = [name, spokenAmount].filter { !$0.isEmpty }
        if let stop, stop.id == shown?.id { parts.append(String(localized: "Used up")) }
        if let reset = shown?.reset(now: now) { parts.append(reset) }
        if let stop, stop.id != shown?.id {
            parts.append(Self.spokenLimit(stop))
            if let reset = stop.reset(now: now) { parts.append(reset) }
        }
        return parts.joined(separator: ", ")
    }

    private var spokenAmount: String {
        guard let left else {
            return isStale ? String(localized: "Usage reading is out of date") : String(localized: "Usage unknown")
        }
        let amount = Self.percent(left)
        return switch period {
        case .fiveHours: String(localized: "\(amount) left of the 5-hour limit")
        case .day: String(localized: "\(amount) left today")
        case .week: String(localized: "\(amount) left this week")
        case .month: String(localized: "\(amount) left this month")
        case nil: String(localized: "\(amount) left")
        }
    }

    private static func spokenLimit(_ window: OCPlanUsage.Window) -> String {
        switch period(window) {
        case .fiveHours: String(localized: "At its 5-hour limit")
        case .day: String(localized: "At its daily limit")
        case .month: String(localized: "At its monthly limit")
        case .week, nil: String(localized: "At a limit")
        }
    }

    static func percent(_ value: Int) -> String {
        (Double(value) / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    /// The period the row's title speaks of: the week, unless no account has a weekly limit. Nil when they differ.
    static func headline(_ gauges: [Self]) -> Period? {
        let periods = Set(gauges.compactMap(\.period))
        if periods.isEmpty || periods.contains(.week) { return .week }
        return periods.count == 1 ? periods.first : nil
    }

    static func heading(_ gauges: [Self]) -> String {
        switch headline(gauges) {
        case .fiveHours: String(localized: "Left in 5 hours")
        case .day: String(localized: "Left today")
        case .week: String(localized: "Left this week")
        case .month: String(localized: "Left this month")
        case nil: String(localized: "Left")
        }
    }

    /// Under the name: a limit the title doesn't cover, and when an empty account is back.
    func caption(under headline: Period?, now: Date = .now) -> String? {
        let other = period == headline ? nil : periodName
        guard stop != nil else { return other }
        let back = back(now: now) ?? String(localized: "At limit")
        return other.map { "\($0)\n\(back)" } ?? back
    }

    private var periodName: String? {
        switch period {
        case .fiveHours: String(localized: "5 hours")
        case .day: String(localized: "Daily")
        case .month: String(localized: "Monthly")
        case .week, nil: nil
        }
    }
}

extension OCUsageLimits {
    /// One ring for each subscription, and one for each Claude account, in the order of the full page.
    func gauges(accountNames: OCClaudeAccountNames? = nil, namesKnown: Bool = true, now: Date = .now) -> [OCUsageGauge] {
        plans.flatMap { plan -> [OCUsageGauge] in
            if let accounts = plan.accounts, !accounts.isEmpty {
                return accounts.map { account in
                    let name = namesKnown
                        ? accountNames?.name(for: account.id) ?? String(localized: "\(plan.name) \(account.ordinal)")
                        : ""
                    return OCUsageGauge(id: account.id, name: name,
                                        windows: account.displayWindows(now: now), isStale: account.isStale(now: now))
                }
            }
            var windows = plan.id == "claude-agent"
                ? plan.claudeCombinedWindows(now: now) : plan.windows.filter { $0.hasReading(now: now) }
            // After two hours the plugin calls a reading unknown, though a limit that was reached still holds.
            let isStale = plan.checkedAt.map { now.timeIntervalSince($0) > 7_200 } == true
            if isStale { windows = windows.filter(\.reached) }
            return [OCUsageGauge(id: plan.id, name: plan.name, windows: windows, isStale: isStale)]
        }
    }
}

/// What the "Plans and limits" row draws. A row with nothing to draw says so in words instead.
enum OCUsageRings: Equatable {
    /// The first reading is on its way. Keeps its room, so nothing moves when it arrives.
    case waiting(Int, lines: Int = 1)
    case accounts([OCUsageGauge])

    private static let countKey = "unbound.usage.rings"
    private static let linesKey = "unbound.usage.lines"

    /// As many rings as the last reading had, or none when this server had nothing to draw.
    static func expected(in defaults: UserDefaults = .standard) -> Self? {
        let count = defaults.object(forKey: countKey) as? Int ?? 4
        return count > 0 ? .waiting(count, lines: max(1, defaults.integer(forKey: linesKey))) : nil
    }

    static func remember(_ limits: OCUsageLimits?, in defaults: UserDefaults = .standard) {
        let gauges = limits?.gauges() ?? []
        let headline = OCUsageGauge.headline(gauges)
        defaults.set(gauges.count, forKey: countKey)
        defaults.set(gauges.contains { $0.caption(under: headline)?.contains("\n") == true } ? 2 : 1, forKey: linesKey)
    }

    func spoken(now: Date = .now) -> String {
        switch self {
        case .waiting: String(localized: "Checking…")
        case .accounts(let gauges): gauges.map { $0.spoken(now: now) }.joined(separator: ". ")
        }
    }
}

/// "Plans and limits" with a small ring for each account, filled by what is left.
struct OCUsageRow<Icon: View>: View {
    let rings: OCUsageRings
    var now = Date.now
    /// Room beside the title. The rings may use more of the row.
    var inset: CGFloat = 16
    var ringInset: CGFloat = 8
    var iconSpacing: CGFloat = 12
    /// A little smaller, so four fit a sidebar without crowding.
    var compact = false
    var weight: Font.Weight?
    @ViewBuilder var icon: Icon
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .footnote) private var scaledText: CGFloat = 13
    @ScaledMetric(relativeTo: .footnote) private var scaledRing: CGFloat = 48

    private var textSize: CGFloat { scaledText * (compact ? 11.0 / 13 : 1) }
    private var diameter: CGFloat { min(scaledRing, typeSize.isAccessibilitySize ? 76 : 60) * (compact ? 44.0 / 48 : 1) }
    private var line: CGFloat { diameter * 5 / 48 }

    private var gauges: [OCUsageGauge] {
        if case .accounts(let gauges) = rings { gauges } else { [] }
    }

    private var cells: [Cell] {
        switch rings {
        case .waiting(let count, let lines):
            (0..<count).map { Cell(id: "waiting.\($0)", caption: String(repeating: " \n", count: lines - 1) + " ") }
        case .accounts(let gauges):
            gauges.map { gauge in
                Cell(id: gauge.id, gauge: gauge,
                     caption: gauge.caption(under: OCUsageGauge.headline(gauges), now: now))
            }
        }
    }

    private struct Cell: Identifiable {
        let id: String
        var gauge: OCUsageGauge?
        var caption: String?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            title.padding(.horizontal, inset)
            if typeSize.isAccessibilitySize {
                // Names need the whole width at the largest sizes, so the accounts stack.
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(cells) { cell in
                        HStack(spacing: 14) {
                            ring(cell.gauge)
                            VStack(alignment: .leading, spacing: 2) {
                                name(cell.gauge)
                                if let caption = cell.caption, cell.gauge != nil { small(caption) }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, inset)
            } else {
                OCUsageColumns(minimum: diameter) {
                    ForEach(cells) { cell in
                        VStack(spacing: 3) {
                            ring(cell.gauge).padding(.bottom, 2)
                            name(cell.gauge).lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.7)
                            // Always there, so an account running out moves nothing.
                            small(cell.caption ?? " ").lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8)
                        }
                        // Keeps neighbouring names apart on a narrow phone.
                        .padding(.horizontal, 3)
                    }
                }
                .padding(.horizontal, ringInset)
            }
        }
        // A selected sidebar row makes its title bold, not the numbers.
        .fontWeight(.regular)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plans and limits")
    }

    private var title: some View {
        // The title takes the row's weight, as the titles beside it do.
        let name = Text("Plans and limits").font(.body).foregroundStyle(palette.ink).fontWeight(weight)
        let heading = small(OCUsageGauge.heading(gauges))
        let chevron = Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
        return ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: iconSpacing) {
                    icon
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        name.fixedSize()
                        Spacer(minLength: 0)
                        heading.fixedSize()
                    }
                    chevron
                }
            }
            HStack(spacing: iconSpacing) {
                icon
                VStack(alignment: .leading, spacing: 2) { name; heading }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                chevron
            }
        }
    }

    /// Gray when the account can't be used now; the accent says there is room.
    private func ring(_ gauge: OCUsageGauge?) -> some View {
        let circle = Circle().inset(by: line / 2)
        let left = gauge?.left
        return ZStack {
            circle.stroke(palette.ink.opacity(0.1), lineWidth: line)
            if let left, left > 0 {
                circle.trim(from: 0, to: Double(left) / 100)
                    .stroke(gauge?.stop == nil ? palette.accent : palette.faint,
                            style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            if gauge != nil {
                Text(verbatim: left.map(OCUsageGauge.percent) ?? "–")
                    .font(.system(size: diameter * 13 / 48)).monospacedDigit()
                    .foregroundStyle(left == nil || gauge?.stop != nil ? palette.muted : palette.ink)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .padding(.horizontal, line)
            }
        }
        .frame(width: diameter, height: diameter)
    }

    private func name(_ gauge: OCUsageGauge?) -> some View {
        let name = gauge?.name ?? ""
        return Text(verbatim: name.isEmpty ? " " : name).font(.system(size: textSize))
            .foregroundStyle(gauge?.stop == nil ? palette.ink : palette.muted)
    }

    private func small(_ words: String) -> Text {
        Text(verbatim: words).font(.system(size: textSize * 12 / 13)).foregroundStyle(palette.muted)
    }
}

extension OCUsageRow where Icon == EmptyView {
    init(rings: OCUsageRings, now: Date = .now) {
        self.init(rings: rings, now: now, iconSpacing: 12) { EmptyView() }
    }
}

/// Up to four across in equal columns, so an account keeps its place; more wrap onto the next row.
private struct OCUsageColumns: Layout {
    let minimum: CGFloat
    private let gap: CGFloat = 8

    private func rows(_ width: CGFloat, _ subviews: Subviews) -> (column: CGFloat, rows: [(items: Range<Int>, height: CGFloat)]) {
        let count = min(4, max(1, Int(width / minimum)))
        let column = width / CGFloat(count)
        return (column, stride(from: 0, to: subviews.count, by: count).map { start in
            let items = start..<min(start + count, subviews.count)
            let height = items.map { subviews[$0].sizeThatFits(.init(width: column, height: nil)).height }.max() ?? 0
            return (items, height)
        })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimum * 4
        let rows = rows(width, subviews).rows
        return CGSize(width: width, height: rows.map(\.height).reduce(0, +) + gap * CGFloat(max(0, rows.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = rows(bounds.width, subviews)
        var y = bounds.minY
        for row in layout.rows {
            for index in row.items {
                let middle = layout.column * (CGFloat(index - row.items.lowerBound) + 0.5)
                subviews[index].place(at: CGPoint(x: bounds.minX + middle, y: y), anchor: .top,
                                      proposal: .init(width: layout.column, height: row.height))
            }
            y += row.height + gap
        }
    }
}
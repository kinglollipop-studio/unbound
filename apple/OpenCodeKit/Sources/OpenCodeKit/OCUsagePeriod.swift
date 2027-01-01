import Foundation

enum OCUsageUnit: String, CaseIterable, Sendable, Equatable {
    case tokens, cost

    var providersNote: String {
        switch self {
        case .tokens: String(localized: "Most tokens are the chat being read again from cache, at a small part of the usual price.")
        case .cost: String(localized: "An estimate at API prices, not a bill. Models on your Mac have no API price.")
        }
    }
}

enum OCUsagePeriod: String, CaseIterable, Identifiable, Sendable, Equatable {
    case week, month, all, dates
    var id: Self { self }
    var title: String {
        switch self {
        case .week: String(localized: "7 days")
        case .month: String(localized: "30 days")
        case .all: String(localized: "All")
        case .dates: String(localized: "Dates")
        }
    }
    var hasArrows: Bool { self == .week || self == .month }
}

/// Stable provider hue and model shade assigned once across the whole history.
struct OCUsageColor: Hashable, Sendable {
    enum Hue: Int, CaseIterable, Hashable, Sendable { case blue, terracotta, teal, amber, purple, rose, green, slate }
    let hue: Hue, shade: Int
}

enum OCUsageFormat {
    static func tokens(_ count: Int, locale: Locale = .current) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(locale))
    }

    static func money(_ amount: Double, locale: Locale = .current) -> String {
        func usd(_ value: Double, digits: Int) -> String {
            value.formatted(.currency(code: "USD").precision(.fractionLength(digits)).locale(locale))
        }
        guard amount.isFinite, amount > 0 else { return usd(0, digits: 2) }
        if amount < 0.01 { return "<" + usd(0.01, digits: 2) }
        return amount < 99.995 ? usd(amount, digits: 2) : usd(amount, digits: 0)
    }

    static func axisMoney(_ amount: Double, locale: Locale = .current) -> String {
        guard amount.isFinite, amount > 0 else { return "0" }
        if amount < 0.01 { return money(amount, locale: locale) }
        let whole = amount.rounded(), digits = abs(amount - whole) < 1e-6 ? 0 : 2
        return (digits == 0 ? whole : amount).formatted(.currency(code: "USD").precision(.fractionLength(digits)).locale(locale))
    }

    static func amount(_ value: Double, unit: OCUsageUnit, locale: Locale = .current) -> String {
        if unit == .cost { return money(value, locale: locale) }
        guard value.isFinite, value > 0 else { return tokens(0, locale: locale) }
        return tokens(value >= Double(Int.max) ? .max : Int(value.rounded()), locale: locale)
    }

    static func percent(_ part: Double, of total: Double, locale: Locale = .current) -> String {
        func pct(_ value: Double) -> String {
            value.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        }
        guard total.isFinite, part.isFinite, total > 0, part > 0 else { return pct(0) }
        let share = part / total
        return share < 0.01 ? "<" + pct(0.01) : pct(share)
    }

    /// Picks a clean Y-axis half-height so grid lines land on 0, step, and 2 * step.
    static func axisStep(for maximum: Double, unit: OCUsageUnit) -> Double {
        guard maximum.isFinite, maximum > 0 else { return 1 }
        let target = max(maximum, unit == .cost ? 0.02 : 2.0)
        let base = pow(10, floor(log10(target / 2)))
        for factor in [1.0, 2.0, 2.5, 5.0, 10.0] {
            let candidate = factor * base
            guard candidate * 2 >= target else { continue }
            let clean = unit == .cost
                ? abs(candidate * 100 - (candidate * 100).rounded()) < 1e-6
                : abs(candidate - candidate.rounded()) < 1e-9
            if clean { return candidate }
        }
        return 10 * base
    }
}

/// Everything the Usage tab displays for one period (and optional selected bar).
struct OCUsageSnapshot: Equatable, Sendable {
    struct Segment: Identifiable, Equatable, Sendable { let id: Int; let color: OCUsageColor; let start, end: Double }
    struct Bucket: Identifiable, Equatable, Sendable { let id: Int; let days: [OCUsageDay]; let segments: [Segment]; let total: Double }
    struct ModelSummary: Identifiable, Equatable, Sendable {
        let id: Int, name: String, color: OCUsageColor, priced: Bool, tokens: Int, cost: Double, value: Double
        let openRouterEstimate: Double?
    }
    struct ProviderSummary: Identifiable, Equatable, Sendable {
        let id: String, name: String, models: [ModelSummary], hasPricedModel: Bool, tokens: Int, cost: Double, value: Double
    }
    struct TaskSummary: Identifiable, Equatable, Sendable {
        let id: String, title: String, isCurrentChat: Bool, tokens: Int, cost: Double, value: Double
    }

    let unit: OCUsageUnit, period: OCUsagePeriod, offset: Int
    let firstDay: OCUsageDay?, lastDay: OCUsageDay, selectedBucket: Int?
    let buckets: [Bucket], barOrder: [Int], axisStep: Double, hasChartData: Bool
    let canGoEarlier: Bool, canGoLater: Bool, activeDays: [OCUsageDay]
    let totalTokens: Int, totalCost: Double
    let openRouterEstimate: Double?
    let providers: [ProviderSummary], breakdown: OCProjectUsage.CostAmounts, tasks: [TaskSummary]
    let colors: [Int: OCUsageColor], timeZone: TimeZone

    var axisTop: Double { axisStep * 2 }
    var activeTotal: Double { unit == .cost ? totalCost : Double(totalTokens) }

    init(
        usage: OCProjectUsage, sessionID: String, period: OCUsagePeriod, offset: Int = 0,
        customRange: (from: OCUsageDay, to: OCUsageDay)? = nil, selectedDays: [OCUsageDay]? = nil,
        unit: OCUsageUnit = .tokens, now: Date = .now, timeZone: TimeZone = .current
    ) {
        let calendar = OCUsageDay.calendar(in: timeZone)
        let bounds = Self.bounds(for: usage, now: now, calendar: calendar)
        let colors = Self.colors(for: usage)
        let byDay = Dictionary(grouping: usage.days, by: \.date).mapValues { $0.flatMap(\.used) }
        let window = Self.periodWindow(period: period, offset: offset, customRange: customRange,
                                       first: bounds.first, last: bounds.last, calendar: calendar)

        // Stacking order and Y scale come from the whole period so selecting a day never shifts bars.
        let periodTotals = Self.aggregate(days: window.days, entriesByDay: byDay)
        var providerPeriod: [String: Double] = [:]
        for (i, pair) in periodTotals where usage.models.indices.contains(i) {
            providerPeriod[usage.models[i].providerTitle, default: 0] += Self.metric(pair, unit: unit)
        }
        let barOrder = periodTotals.keys
            .filter { usage.models.indices.contains($0) && Self.metric(periodTotals[$0], unit: unit) > 0 }
            .sorted { l, r in
                let lp = providerPeriod[usage.models[l].providerTitle] ?? 0
                let rp = providerPeriod[usage.models[r].providerTitle] ?? 0
                if lp != rp { return lp > rp }
                let lv = Self.metric(periodTotals[l], unit: unit), rv = Self.metric(periodTotals[r], unit: unit)
                return lv != rv ? lv > rv : l < r
            }

        let buckets = Self.bucketDays(window.days).enumerated().map { index, days -> Bucket in
            let totals = Self.aggregate(days: days, entriesByDay: byDay)
            var cursor = 0.0, segments: [Segment] = []
            for i in barOrder {
                let amount = Self.metric(totals[i], unit: unit)
                guard amount > 0 else { continue }
                segments.append(Segment(id: i, color: colors[i] ?? OCUsageColor(hue: .slate, shade: 0),
                                        start: cursor, end: cursor + amount))
                cursor += amount
            }
            return Bucket(id: index, days: days, segments: segments, total: cursor)
        }

        let maxBucket = buckets.map(\.total).max() ?? 0
        let validSelected = selectedDays.flatMap { days in buckets.firstIndex { $0.days == days } }
        let activeDays = validSelected.map { buckets[$0].days } ?? window.days
        let activeTotals = Self.aggregate(days: activeDays, entriesByDay: byDay)

        var tokenSum = OCProjectUsage.TokenCounts(), costSum = OCProjectUsage.CostAmounts()
        var estimateSum: Double?
        var byProvider: [String: [ModelSummary]] = [:]
        for (i, pair) in activeTotals where (pair.tokens.total > 0 || pair.cost.total > 0) && usage.models.indices.contains(i) {
            tokenSum.add(pair.tokens)
            costSum.add(pair.cost)
            let model = usage.models[i]
            let estimate = model.priced ? nil : pair.openRouterEstimate
            if let estimate { estimateSum = (estimateSum ?? 0) + estimate }
            byProvider[model.providerTitle, default: []].append(ModelSummary(
                id: i, name: model.name, color: colors[i] ?? OCUsageColor(hue: .slate, shade: 0),
                priced: model.priced, tokens: pair.tokens.total, cost: pair.cost.total,
                value: unit == .cost ? pair.cost.total : Double(pair.tokens.total), openRouterEstimate: estimate
            ))
        }

        let providers = byProvider.map { name, items -> ProviderSummary in
            let sorted = items.sorted { l, r in
                if l.value != r.value { return l.value > r.value }
                if l.priced != r.priced { return l.priced }
                return l.tokens != r.tokens ? l.tokens > r.tokens : l.id < r.id
            }
            let tokens = sorted.reduce(0) { OCProjectUsage.TokenCounts.sum($0, $1.tokens) }
            let cost = sorted.reduce(0.0) { $0 + $1.cost }
            return ProviderSummary(id: name, name: name, models: sorted, hasPricedModel: sorted.contains(where: \.priced),
                                   tokens: tokens, cost: cost, value: unit == .cost ? cost : Double(tokens))
        }.sorted { l, r in
            if l.value != r.value { return l.value > r.value }
            if l.hasPricedModel != r.hasPricedModel { return l.hasPricedModel }
            return l.tokens != r.tokens ? l.tokens > r.tokens : l.name < r.name
        }

        let activeSet = Set(activeDays)
        let tasks = usage.tasks.compactMap { row -> TaskSummary? in
            var tokens = 0, cost = 0.0
            for (day, amount) in row.days where activeSet.contains(day) {
                tokens = OCProjectUsage.TokenCounts.sum(tokens, amount.tokens)
                cost += amount.cost
            }
            guard tokens > 0 || cost > 0 else { return nil }
            let isCurrent = row.id == sessionID
            let title = isCurrent ? String(localized: "This chat itself") : (row.title.isEmpty ? String(localized: "Untitled task") : row.title)
            return TaskSummary(id: row.id, title: title, isCurrentChat: isCurrent, tokens: tokens, cost: cost,
                               value: unit == .cost ? cost : Double(tokens))
        }.sorted { $0.value != $1.value ? $0.value > $1.value : $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.id < $1.id }

        self.unit = unit; self.period = period; self.offset = window.offset
        firstDay = bounds.first; lastDay = bounds.last; self.selectedBucket = validSelected
        self.buckets = buckets; self.barOrder = barOrder
        axisStep = OCUsageFormat.axisStep(for: maxBucket, unit: unit); hasChartData = maxBucket > 0
        canGoEarlier = window.canGoEarlier; canGoLater = window.canGoLater; self.activeDays = activeDays
        totalTokens = tokenSum.total; totalCost = costSum.total; self.providers = providers
        openRouterEstimate = estimateSum
        breakdown = unit == .cost ? costSum
            : .init(input: Double(tokenSum.input), output: Double(tokenSum.output),
                    cacheRead: Double(tokenSum.cacheRead), cacheWrite: Double(tokenSum.cacheWrite))
        self.tasks = tasks; self.colors = colors; self.timeZone = timeZone
    }

    func labeledBucketIndices(largeText: Bool = false) -> [Int] {
        guard !buckets.isEmpty else { return [] }
        let every = buckets.count <= 7 ? 1 : Int(ceil(Double(buckets.count) / (largeText ? 3 : 5)))
        var labels = buckets.indices.filter { (buckets.count - 1 - $0) % every == 0 }
        // In dense periods, replace the nearest label rather than adding another.
        if every > 1, let selectedBucket {
            let distanceFromLast = buckets.count - 1 - selectedBucket
            let slotsFromLast = (distanceFromLast + every / 2) / every
            labels[max(0, labels.count - 1 - slotsFromLast)] = selectedBucket
        }
        return labels
    }

    func rangeLabel(now: Date = .now, locale: Locale = .current) -> String { formatRange(activeDays, now: now, locale: locale) }

    func bucketLabel(_ index: Int, now: Date = .now, locale: Locale = .current) -> String {
        buckets.indices.contains(index) ? formatRange(buckets[index].days, now: now, locale: locale) : String(localized: "No days")
    }

    func axisLabel(_ index: Int, locale: Locale = .current) -> String {
        guard buckets.indices.contains(index), let day = buckets[index].days.first else { return "" }
        let calendar = OCUsageDay.calendar(in: timeZone)
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
        let dailyShort = buckets.count <= 7 && buckets.allSatisfy { $0.days.count == 1 }
        return day.date(in: calendar).formatted(dailyShort ? style.weekday(.abbreviated) : style.month(.abbreviated).day())
    }

    func sinceLabel(now: Date = .now, locale: Locale = .current) -> String? {
        guard let firstDay else { return nil }
        let calendar = OCUsageDay.calendar(in: timeZone)
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).month(.wide).day()
        return firstDay.date(in: calendar).formatted(firstDay.year == OCUsageDay(now, in: calendar).year ? style : style.year())
    }

    static func defaultCustomRange(for usage: OCProjectUsage, now: Date = .now, timeZone: TimeZone = .current) -> (from: OCUsageDay, to: OCUsageDay) {
        let calendar = OCUsageDay.calendar(in: timeZone)
        let bounds = Self.bounds(for: usage, now: now, calendar: calendar)
        return Self.defaultCustomRange(first: bounds.first, last: bounds.last, calendar: calendar)
    }

    /// Assigns one hue per provider and a shade per model across the whole history.
    static func colors(for usage: OCProjectUsage) -> [Int: OCUsageColor] {
        var byModel: [Int: Int] = [:]
        for day in usage.days {
            for entry in day.used where usage.models.indices.contains(entry.model) {
                byModel[entry.model] = OCProjectUsage.TokenCounts.sum(byModel[entry.model] ?? 0, entry.tokens.total)
            }
        }
        let byTitle: [String: [Int]] = Dictionary(grouping: usage.models.indices) { usage.models[$0].providerTitle }
        let grouped = byTitle.map { title, indices -> (title: String, models: [Int], total: Int, preferred: OCUsageColor.Hue?) in
            let models = indices.sorted { l, r in
                let lt: Int = byModel[l] ?? 0, rt: Int = byModel[r] ?? 0
                if lt != rt { return lt > rt }
                return l < r
            }
            let total = models.reduce(0) { OCProjectUsage.TokenCounts.sum($0, byModel[$1] ?? 0) }
            let preferred = models.compactMap { preferredHue(for: usage.models[$0].providerID) }.first
            return (title: title, models: models, total: total, preferred: preferred)
        }.sorted { $0.total != $1.total ? $0.total > $1.total : ($0.models.first ?? 0) < ($1.models.first ?? 0) }

        // Give known providers their own hue first so an unknown provider can't take it.
        var used: Set<OCUsageColor.Hue> = [], byProvider: [String: OCUsageColor.Hue] = [:]
        for g in grouped { if let hue = g.preferred, used.insert(hue).inserted { byProvider[g.title] = hue } }
        let all = OCUsageColor.Hue.allCases
        var overflow = 0
        for g in grouped where byProvider[g.title] == nil {
            if let free = all.first(where: { !used.contains($0) }) { used.insert(free); byProvider[g.title] = free }
            else { byProvider[g.title] = all[overflow % all.count]; overflow += 1 }
        }
        var result: [Int: OCUsageColor] = [:]
        for g in grouped {
            let hue = byProvider[g.title] ?? .slate
            for (shade, index) in g.models.enumerated() { result[index] = OCUsageColor(hue: hue, shade: shade) }
        }
        return result
    }

    private static func preferredHue(for providerID: String) -> OCUsageColor.Hue? {
        let lower = providerID.lowercased()
        if OCProviderName.isLocal(lower) { return .teal }
        return switch lower {
        case "openai", "github-copilot", "azure": .blue
        case "anthropic", "claude-agent": .terracotta
        case "xai": .amber
        case "google", "google-vertex", "google-ai-plan": .purple
        default: nil
        }
    }

    private func formatRange(_ days: [OCUsageDay], now: Date, locale: Locale) -> String {
        guard let first = days.first, let last = days.last else { return String(localized: "No days") }
        let calendar = OCUsageDay.calendar(in: timeZone), year = OCUsageDay(now, in: calendar).year
        let base = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).month(.abbreviated).day()
        let style = first.year != year || last.year != year ? base.year() : base
        let start = first.date(in: calendar).formatted(style)
        return first == last ? start : String(localized: "\(start) to \(last.date(in: calendar).formatted(style))")
    }

    static func selectionAfterRefresh(
        _ selectedDays: [OCUsageDay]?, in usage: OCProjectUsage, period: OCUsagePeriod, offset: Int = 0,
        customRange: (from: OCUsageDay, to: OCUsageDay)? = nil, now: Date = .now, timeZone: TimeZone
    ) -> [OCUsageDay]? {
        guard let selectedDays else { return nil }
        let calendar = OCUsageDay.calendar(in: timeZone)
        let bounds = Self.bounds(for: usage, now: now, calendar: calendar)
        let window = Self.periodWindow(period: period, offset: offset, customRange: customRange,
                                       first: bounds.first, last: bounds.last, calendar: calendar)
        return Self.bucketDays(window.days).contains(selectedDays) ? selectedDays : nil
    }

    private struct Window { let days: [OCUsageDay]; let offset: Int; let canGoEarlier, canGoLater: Bool }

    private static func bounds(for usage: OCProjectUsage, now: Date, calendar: Calendar) -> (first: OCUsageDay?, last: OCUsageDay) {
        let today = OCUsageDay(now, in: calendar)
        var days = usage.days.map(\.date) + usage.tasks.flatMap { Array($0.days.keys) }
        if let since = usage.since { days.append(OCUsageDay(since, in: calendar)) }
        return (days.min(), max(today, days.max() ?? today))
    }

    private static func defaultCustomRange(first: OCUsageDay?, last: OCUsageDay, calendar: Calendar) -> (from: OCUsageDay, to: OCUsageDay) {
        let twoWeeksAgo = last.adding(days: -13, in: calendar)
        return (first.map { max($0, twoWeeksAgo) } ?? last, last)
    }

    private static func periodWindow(
        period: OCUsagePeriod, offset: Int, customRange: (from: OCUsageDay, to: OCUsageDay)?,
        first: OCUsageDay?, last: OCUsageDay, calendar: Calendar
    ) -> Window {
        switch period {
        case .week, .month:
            let span = period == .week ? 7 : 30
            guard let first else {
                return Window(days: enumerate(from: last.adding(days: -(span - 1), in: calendar), to: last, in: calendar),
                              offset: 0, canGoEarlier: false, canGoLater: false)
            }
            let totalDays = max(1, first.days(until: last, in: calendar) + 1)
            let safeOffset = min(max(offset, 0), max(0, (totalDays - 1) / span))
            let end = last.adding(days: -(safeOffset * span), in: calendar)
            let start = max(first, end.adding(days: -(span - 1), in: calendar))
            return Window(days: enumerate(from: start, to: end, in: calendar), offset: safeOffset,
                          canGoEarlier: start > first, canGoLater: safeOffset > 0)
        case .all:
            let days = first.map { enumerate(from: $0, to: last, in: calendar) } ?? []
            return Window(days: days, offset: 0, canGoEarlier: false, canGoLater: false)
        case .dates:
            let range = customRange ?? defaultCustomRange(first: first, last: last, calendar: calendar)
            let start = min(max(range.from, first ?? last), last)
            let end = min(max(range.to, start), last)
            let days = enumerate(from: start, to: end, in: calendar)
            return Window(days: days, offset: 0, canGoEarlier: false, canGoLater: false)
        }
    }

    private static func enumerate(from start: OCUsageDay, to end: OCUsageDay, in calendar: Calendar) -> [OCUsageDay] {
        let count = start.days(until: end, in: calendar)
        return count >= 0 ? (0...count).map { start.adding(days: $0, in: calendar) } : []
    }

    private static func bucketDays(_ days: [OCUsageDay]) -> [[OCUsageDay]] {
        guard !days.isEmpty else { return [] }
        let width = days.count > 45 ? 7 : 1
        var out: [[OCUsageDay]] = [], end = days.count
        while end > 0 {
            let start = max(0, end - width)
            out.append(Array(days[start..<end]))
            end = start
        }
        return out.reversed()
    }

    private struct ModelAggregate {
        var tokens = OCProjectUsage.TokenCounts()
        var cost = OCProjectUsage.CostAmounts()
        var openRouterEstimate: Double?
    }

    private static func aggregate(days: [OCUsageDay], entriesByDay: [OCUsageDay: [OCProjectUsage.Entry]]) -> [Int: ModelAggregate] {
        var totals: [Int: ModelAggregate] = [:]
        for day in days {
            for entry in entriesByDay[day] ?? [] {
                var current = totals[entry.model] ?? ModelAggregate()
                current.tokens.add(entry.tokens)
                if let cost = entry.cost { current.cost.add(cost) }
                if let estimate = entry.openRouterEstimate { current.openRouterEstimate = (current.openRouterEstimate ?? 0) + estimate }
                totals[entry.model] = current
            }
        }
        return totals
    }

    private static func metric(_ pair: ModelAggregate?, unit: OCUsageUnit) -> Double {
        pair.map { unit == .cost ? $0.cost.total : Double($0.tokens.total) } ?? 0
    }
}

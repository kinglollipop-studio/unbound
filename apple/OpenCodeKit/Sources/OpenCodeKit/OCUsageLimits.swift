import Foundation

/// How much of one subscription is used. Unbound's OpenCode plugin reads it on the server.
struct OCPlanUsage: Sendable, Equatable, Identifiable {
    private static let claudeReadingLifetime: TimeInterval = 7_200

    struct Pace: Sendable, Equatable {
        enum Status: String, Sendable {
            case unknown
            case lastsToReset = "lasts-to-reset"
            case runsOut = "runs-out"
            case usedUp = "used-up"
        }

        struct Estimate: Sendable, Equatable {
            let status: Status
            let at: Date?

            init?(_ native: OCValue) {
                guard let status = native["status"].string.flatMap(Status.init(rawValue:)) else { return nil }
                self.status = status
                at = OCPlanUsage.date(native["at"])
            }

            fileprivate var native: OCValue {
                var values: OCValue = ["status": .string(status.rawValue)]
                if let at { values["at"] = .number(Decimal(at.timeIntervalSince1970 * 1_000)) }
                return values
            }
        }

        let observedAt: Date
        let average: Estimate

        init?(_ native: OCValue) {
            guard case .object = native,
                  let observedAt = OCPlanUsage.date(native["observedAt"]),
                  let average = Estimate(native["average"]) else { return nil }
            self.observedAt = observedAt
            self.average = average
        }

        fileprivate var native: OCValue {
            ["observedAt": .number(Decimal(observedAt.timeIntervalSince1970 * 1_000)), "average": average.native]
        }
    }

    struct PaceLine: Sendable, Equatable {
        let early: String?
        let rest: String
        var text: String { early.map { "\($0) \(rest)" } ?? rest }
    }

    struct Window: Sendable, Equatable, Identifiable {
        private static let paceLifetime: TimeInterval = 7_200
        let id: String
        let label: String?
        /// Nil when the service only said that nothing is left.
        let percent: Double?
        let reached: Bool
        let resetsAt: Date?
        let pace: Pace?

        init?(_ native: OCValue) {
            guard let id = native["id"].string else { return nil }
            self.id = id
            label = native["label"].string
            percent = native["percent"].decimal.flatMap { value in
                guard value >= 0, value <= 100 else { return nil }
                return Double(truncating: value as NSDecimalNumber)
            }
            reached = native["reached"].bool ?? false
            resetsAt = OCPlanUsage.date(native["resetAt"])
            pace = Pace(native["pace"])
        }

        enum Level { case normal, near, reached }
        var level: Level { reached ? .reached : (percent ?? 0) >= 95 ? .near : .normal }
        fileprivate var rank: Double { reached ? 101 : percent ?? 0 }

        func hasReading(now: Date) -> Bool {
            (reached || percent != nil) && resetsAt.map { $0 > now } != false
        }

        /// Rounded down, so 99.6% doesn't look used up.
        var amount: String {
            guard let percent else { return reached ? String(localized: "Used up") : String(localized: "Usage unknown") }
            let fraction = reached ? 1 : Double(Int(percent)) / 100
            return String(localized: "\(fraction.formatted(.percent.precision(.fractionLength(0)))) used")
        }

        fileprivate var amountLeft: String? {
            guard let used = reached ? 100 : percent else { return nil }
            // Round up so a window that still has room never says it is empty.
            let fraction = Double(100 - Int(used)) / 100
            return String(localized: "\(fraction.formatted(.percent.precision(.fractionLength(0)))) left")
        }

        func reset(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> String? {
            guard let resetsAt else { return nil }
            let zone = calendar.timeZone
            let time = resetsAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: zone))
            if calendar.isDate(resetsAt, inSameDayAs: now) { return String(localized: "Resets today at \(time)") }
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: zone)
            let day = resetsAt.formatted(resetsAt.timeIntervalSince(now) < 6 * 86_400 ? style.weekday(.wide) : style.month(.wide).day())
            return String(localized: "Resets \(day) at \(time)")
        }

        func paceLine(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) -> PaceLine? {
            guard let pace, now.timeIntervalSince(pace.observedAt) <= Self.paceLifetime else { return nil }
            switch pace.average.status {
            case .usedUp:
                return PaceLine(early: nil, rest: String(localized: "Used up"))
            case .lastsToReset:
                return PaceLine(early: nil, rest: String(localized: "Lasts until the reset"))
            case .unknown:
                return PaceLine(early: nil, rest: String(localized: "Too early to tell"))
            case .runsOut:
                guard let at = pace.average.at, let resetsAt, at < resetsAt else { return nil }
                let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                let day: String
                if calendar.isDate(at, inSameDayAs: now) {
                    day = String(localized: "today")
                } else if at.timeIntervalSince(now) < 6 * 86_400 {
                    day = at.formatted(style.weekday(.wide))
                } else {
                    day = at.formatted(style.month(.wide).day())
                }
                let time = at.formatted(calendar.component(.minute, from: at) == 0 ? style.hour() : style.hour().minute())
                let when = String(localized: "\(day) at \(time)")
                let hours = max(1, Int((resetsAt.timeIntervalSince(at) / 3_600).rounded()))
                let before = hours == 1
                    ? String(localized: "about 1 hour before the reset")
                    : String(localized: "about \(hours) hours before the reset")
                return PaceLine(early: String(localized: "Runs out \(when),"), rest: before)
            }
        }
    }

    struct Account: Sendable, Equatable, Identifiable {
        enum State: String, Sendable { case ok, near, reached, unknown, stale }

        let id: String
        let ordinal: Int
        let state: State
        let windows: [Window]
        let checkedAt: Date?

        init?(_ native: OCValue) {
            guard let id = native["id"].string, !id.isEmpty, let ordinal = native["ordinal"].int, ordinal > 0 else { return nil }
            self.id = id
            self.ordinal = ordinal
            state = native["state"].string.flatMap(State.init(rawValue:)) ?? .unknown
            windows = native["windows"].array.compactMap(Window.init)
            checkedAt = OCPlanUsage.date(native["checkedAt"])
        }

        /// The account name to show. Nil while the saved names haven't been read yet,
        /// so the default label never appears over a name the owner chose.
        func label(using names: OCClaudeAccountNames?, namesKnown: Bool = true) -> String? {
            guard namesKnown else { return nil }
            return names?.name(for: id) ?? String(localized: "Account \(ordinal)")
        }

        func title(using names: OCClaudeAccountNames?) -> String {
            label(using: names) ?? String(localized: "Account \(ordinal)")
        }

        func displayWindows(now: Date) -> [Window] {
            // The state summarizes account-wide limits. A current model-specific
            // window can still be valid when the account-wide reading is unknown.
            guard checkedAt != nil, !isStale(now: now) else { return [] }
            return windows.filter { $0.hasReading(now: now) }
        }

        func isStale(now: Date) -> Bool {
            // Match the plugin's two-hour limit when this screen holds an older snapshot.
            state == .stale || checkedAt.map { now.timeIntervalSince($0) > OCPlanUsage.claudeReadingLifetime } == true
        }
    }

    let id: String
    let name: String
    /// Whether the service can say how much is used before it runs out.
    let isReadable: Bool
    let models: [String]
    let windows: [Window]
    /// Present only for a trusted Claude multi-account reading, not a provider-wide allowance.
    let accounts: [Account]?
    let creditsLeft: Double?
    let hasCredits: Bool
    let checkedAt: Date?

    init?(_ native: OCValue) {
        guard let id = native["provider"].string, let name = native["name"].string else { return nil }
        self.id = id
        self.name = name
        isReadable = native["readable"].bool ?? false
        models = native["usedBy"].array.compactMap(\.string)
        if id == "claude-agent", case .array(let rows) = native["accounts"] {
            var seen = Set<String>()
            accounts = rows.compactMap(Account.init).filter { seen.insert($0.id).inserted }
                .sorted { $0.ordinal < $1.ordinal }
            // Provider-wide Claude readings may describe just the linked account.
            windows = []
        } else {
            accounts = nil
            windows = native["windows"].array.compactMap(Window.init)
        }
        hasCredits = native["credits"]["has"].bool ?? false
        creditsLeft = native["credits"]["left"].decimal.map { Double(truncating: $0 as NSDecimalNumber) }
        checkedAt = Self.date(native["checkedAt"])
    }

    var usedBy: String? {
        models.isEmpty ? nil : String(localized: "Used by \(models.formatted(.list(type: .and)))")
    }

    func claudeCombinedWindows(now: Date) -> [Window] {
        guard accounts == nil, let checkedAt, now.timeIntervalSince(checkedAt) <= Self.claudeReadingLifetime else { return [] }
        return windows.filter { $0.hasReading(now: now) }
    }

    var note: String? {
        if accounts?.isEmpty == false { return nil }
        if hasCredits {
            guard let creditsLeft else { return String(localized: "Has purchased credits") }
            return String(localized: "\(creditsLeft.formatted(.number.precision(.fractionLength(0)))) purchased credits left")
        }
        guard windows.isEmpty else { return nil }
        return isReadable ? String(localized: "Usage couldn’t be read right now") : String(localized: "Shown when it runs out")
    }

    private static func date(_ native: OCValue) -> Date? {
        native.decimal.map { Date(timeIntervalSince1970: Double(truncating: $0 as NSDecimalNumber) / 1000) }
    }
}

/// One connected API-key provider's credit balance or flat plan, as the server reads it.
struct OCProviderBalance: Sendable, Equatable, Identifiable {
    enum Kind: String, Sendable {
        case credit
        case plan
        case notOffered = "not-offered"
        case unknown
    }

    enum State: String, Sendable {
        case ok
        case near
        case reached
        case unknown
        case unavailable
    }

    enum Tone: Sendable {
        case normal
        case low
        case reached
        case muted
    }

    struct Money: Sendable, Equatable {
        let left: Double
        let currency: String
    }

    /// Usage counted on this server from OpenCode's own step records. Optional:
    /// Limits before 0.2.4, and a count still being prepared, send none.
    struct Usage: Sendable, Equatable {
        struct Totals: Sendable, Equatable {
            let answers: Int
            let tokens: Int
            let costUsd: Double?

            init?(_ native: OCValue) {
                guard case .object = native, let answers = native["answers"].int, answers >= 0,
                      let tokens = native["tokens"].int, tokens >= 0 else { return nil }
                self.answers = answers
                self.tokens = tokens
                if let cost = native["costUsd"].decimal {
                    let value = Double(truncating: cost as NSDecimalNumber)
                    costUsd = value.isFinite && value >= 0 ? value : nil
                } else {
                    costUsd = nil
                }
            }

            func answersText(locale: Locale = .current) -> String {
                answers.formatted(.number.locale(locale))
            }

            func tokensText(locale: Locale = .current) -> String {
                OCUsageFormat.tokens(tokens, locale: locale)
            }

            func costText(locale: Locale = .current) -> String? {
                costUsd.map { $0.formatted(.currency(code: "USD").precision(.fractionLength(2)).locale(locale)) }
            }

            fileprivate var native: OCValue {
                var values: OCValue = ["answers": .number(Decimal(answers)), "tokens": .number(Decimal(tokens))]
                if let costUsd { values["costUsd"] = .number(Decimal(costUsd)) }
                return values
            }
        }

        struct Wait: Sendable, Equatable {
            let averageMs: Double
            let samples: Int
            let minutes: Int

            init?(_ native: OCValue) {
                guard case .object = native, let average = native["averageMs"].decimal,
                      let samples = native["samples"].int, samples > 0,
                      let minutes = native["minutes"].int, minutes > 0 else { return nil }
                let value = Double(truncating: average as NSDecimalNumber)
                guard value.isFinite, value >= 0 else { return nil }
                averageMs = value
                self.samples = samples
                self.minutes = minutes
            }

            func waitText(locale: Locale = .current) -> String {
                if averageMs < 1_000 {
                    return String(localized: "\(Int(averageMs.rounded())) ms")
                }
                let seconds = averageMs / 1_000
                let number = seconds.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
                return String(localized: "\(number) s")
            }

            fileprivate var native: OCValue {
                ["averageMs": .number(Decimal(averageMs)), "samples": .number(Decimal(samples)),
                 "minutes": .number(Decimal(minutes))]
            }
        }

        /// Agents answering now, requests waiting for their first word, and the day's peak.
        /// Older limits plugins send none, which reads as unknown and leaves this part out.
        struct Live: Sendable, Equatable {
            let limit: Int
            let answering: Int
            let waiting: Int
            let peak: Int
            let peakSince: Date?

            init?(_ native: OCValue) {
                guard case .object = native, let limit = native["limit"].int, limit > 0,
                      let answering = native["answering"].int, answering >= 0,
                      let waiting = native["waiting"].int, waiting >= 0,
                      let peak = native["peak"].int, peak >= 0 else { return nil }
                self.limit = limit
                self.answering = answering
                self.waiting = waiting
                self.peak = peak
                if let since = native["peakSince"].decimal {
                    let value = Double(truncating: since as NSDecimalNumber)
                    peakSince = value.isFinite ? Date(timeIntervalSince1970: value / 1_000) : nil
                } else {
                    peakSince = nil
                }
            }

            func answeringText() -> String {
                String(localized: "\(answering) of \(limit)")
            }

            func waitingText(locale: Locale = .current) -> String {
                waiting.formatted(.number.locale(locale))
            }

            func peakText(locale: Locale = .current) -> String {
                peak.formatted(.number.locale(locale))
            }

            /// When today's peak started being counted, if the server only began watching after midnight.
            func peakSinceText(timeZone: String? = nil, locale: Locale = .current) -> String? {
                guard let peakSince else { return nil }
                var calendar = Calendar(identifier: .gregorian)
                if let timeZone, let zone = TimeZone(identifier: timeZone) { calendar.timeZone = zone }
                let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
                return peakSince.formatted(style)
            }

            fileprivate var native: OCValue {
                var values: OCValue = [
                    "limit": .number(Decimal(limit)), "answering": .number(Decimal(answering)),
                    "waiting": .number(Decimal(waiting)), "peak": .number(Decimal(peak)),
                ]
                if let peakSince {
                    // Round to whole milliseconds so an offline copy reads back the same instant.
                    values["peakSince"] = .number(Decimal(Int64((peakSince.timeIntervalSince1970 * 1_000).rounded())))
                }
                return values
            }
        }

        let counted: String
        let timeZone: String?
        let today: Totals?
        let last7Days: Totals?
        let wait: Wait?
        let live: Live?

        init?(_ native: OCValue) {
            guard case .object = native, let counted = native["counted"].string, counted == "server" else { return nil }
            let today = Totals(native["today"])
            let week = Totals(native["last7Days"])
            let live = Live(native["live"])
            let hasTotals = today != nil && week != nil
            guard hasTotals || live != nil else { return nil }
            self.counted = counted
            timeZone = native["timeZone"].string
            self.today = hasTotals ? today : nil
            last7Days = hasTotals ? week : nil
            wait = Wait(native["wait"])
            self.live = live
        }

        fileprivate func native(includeLive: Bool = true) -> OCValue {
            guard today != nil || (includeLive && live != nil) else { return .null }
            var values: OCValue = ["counted": .string(counted)]
            if let today, let last7Days {
                values["today"] = today.native
                values["last7Days"] = last7Days.native
            }
            if let timeZone { values["timeZone"] = .string(timeZone) }
            if let wait { values["wait"] = wait.native }
            if includeLive, let live { values["live"] = live.native }
            return values
        }
    }

    let id: String
    let name: String
    /// Provider identity shared by plans and keys of one provider; older plugins send none.
    let group: String?
    let kind: Kind
    let state: State
    let balance: Money?
    let planName: String?
    let note: String?
    let usage: Usage?
    let billingURL: URL?
    let checkedAt: Date?

    init?(_ native: OCValue) {
        guard let id = native["provider"].string, !id.isEmpty else { return nil }
        self.id = id
        let name = native["name"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = name.isEmpty ? id : name
        let group = native["group"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.group = group.isEmpty ? nil : group
        kind = native["kind"].string.flatMap(Kind.init(rawValue:)) ?? .unknown
        state = native["state"].string.flatMap(State.init(rawValue:)) ?? .unknown
        if kind == .credit || kind == .plan, let left = native["balance"]["left"].decimal {
            let value = Double(truncating: left as NSDecimalNumber)
            let code = native["balance"]["currency"].string?
                .trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
            balance = value.isFinite ? Money(left: value, currency: code.isEmpty ? "USD" : code) : nil
        } else {
            balance = nil
        }
        if kind == .plan {
            let plan = native["plan"]["name"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            planName = plan.isEmpty ? nil : plan
            usage = Usage(native["usage"])
        } else {
            planName = nil
            usage = nil
        }
        let note = native["note"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.note = note.isEmpty ? nil : note
        if let raw = native["billingUrl"].string?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
           (scheme == "https" || scheme == "http"), url.host != nil {
            billingURL = url
        } else {
            billingURL = nil
        }
        checkedAt = native["checkedAt"].decimal.map {
            Date(timeIntervalSince1970: Double(truncating: $0 as NSDecimalNumber) / 1000)
        }
    }

    var tone: Tone {
        guard kind == .credit, balance != nil else { return kind == .plan ? .muted : .normal }
        switch state {
        case .near: return .low
        case .reached: return .reached
        default: return .normal
        }
    }

    func balanceText(locale: Locale = .current) -> String? {
        guard kind == .credit, let balance, balance.left.isFinite else { return nil }
        let amount = max(0, balance.left).formatted(
            .currency(code: balance.currency).precision(.fractionLength(2)).locale(locale)
        )
        return String(localized: "\(amount) left")
    }

    var planText: String? {
        guard kind == .plan else { return nil }
        return planName ?? String(localized: "Plan")
    }

    /// The plan tier line only when it says something beyond the generic "Plan".
    var planSubtitle: String? {
        guard kind == .plan, let planName, planName != String(localized: "Plan") else { return nil }
        return planName
    }

    /// A flat plan's own account wallet, shown plainly without a low-balance warning.
    func planBalanceText(locale: Locale = .current) -> String? {
        guard kind == .plan, let balance, balance.left.isFinite else { return nil }
        return max(0, balance.left).formatted(
            .currency(code: balance.currency).precision(.fractionLength(2)).locale(locale)
        )
    }

    /// Prefer the server's group and billing host; older OpenScale rows may have neither.
    var providerGroupKey: String {
        if let group { return group }
        if let host = billingURL?.host?.lowercased(), !host.isEmpty { return host }
        if isOpenScalePlan { return "app.openscale.so" }
        return id
    }

    var displayNote: String? {
        switch kind {
        case .plan:
            return note
        case .credit:
            return balance == nil ? (note ?? String(localized: "Couldn’t check balance")) : note
        case .notOffered:
            return note ?? String(localized: "Balance isn’t available with an API key")
        case .unknown:
            return note ?? String(localized: "Couldn’t check balance")
        }
    }

    var showsBillingLink: Bool {
        billingURL != nil && (kind == .notOffered || kind == .unknown)
    }

    /// OpenScale flat plans are the pair worker placement moves between.
    var isOpenScalePlan: Bool {
        guard kind == .plan else { return false }
        if billingURL?.host?.lowercased() == "app.openscale.so" { return true }
        return id == "openscale-plan" || id.hasPrefix("openscale-plan-")
    }
}

struct OCUsageLimits: Sendable, Equatable {
    let plans: [OCPlanUsage]
    /// Added by Limits 0.2.0. An older server has no field, which reads as no rows.
    let balances: [OCProviderBalance]
    let alerts: Bool

    init?(_ native: OCValue) {
        guard case .array(let rows) = native["providers"] else { return nil }
        plans = rows.compactMap(OCPlanUsage.init)
        balances = native["balances"].array.compactMap(OCProviderBalance.init)
        alerts = native["alerts"].bool ?? true
    }

    var claudeAccounts: [OCPlanUsage.Account] {
        plans.first { $0.id == "claude-agent" }?.accounts ?? []
    }

    struct ProviderGroup: Sendable, Equatable, Identifiable {
        let id: String
        let name: String
        let rows: [OCProviderBalance]

        var plans: [OCProviderBalance] { rows.filter { $0.kind == .plan } }
        var credits: [OCProviderBalance] { rows.filter { $0.kind != .plan } }
        var planRows: Int { plans.count }
    }

    /// Flat plans and credits grouped by provider, in the server's row order.
    var providerGroups: [ProviderGroup] {
        var order: [String] = []
        var buckets: [String: [OCProviderBalance]] = [:]
        for row in balances {
            let key = row.providerGroupKey
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(row)
        }
        return order.map { key in
            let rows = buckets[key] ?? []
            return ProviderGroup(id: key, name: Self.groupTitle(rows, key: key), rows: rows)
        }
    }

    var planGroups: [ProviderGroup] { providerGroups.filter { $0.rows.contains { $0.kind == .plan } } }
    var creditOnlyGroups: [ProviderGroup] { providerGroups.filter { !$0.rows.contains { $0.kind == .plan } } }

    /// The one entry name when several plans/keys belong to a provider, for the settings summary.
    var flatPlanGroupTitles: [String] {
        planGroups.filter { $0.rows.count > 1 }.map(\.name)
    }

    static func groupTitle(_ rows: [OCProviderBalance], key: String) -> String {
        let plans = rows.filter { $0.kind == .plan }
        if plans.count > 1 {
            let common = commonTitle(plans.map(\.name))
            if let common { return common }
        }
        if let credit = rows.first(where: { $0.kind == .credit }) {
            let name = credit.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = name.firstIndex(of: "("), name[..<open].trimmingCharacters(in: .whitespaces).isEmpty == false {
                return String(name[..<open]).trimmingCharacters(in: .whitespaces)
            }
            if !name.isEmpty { return name }
        }
        if plans.count == 1 { return plans[0].name }
        if let first = rows.first?.name, !first.isEmpty { return first }
        return key
    }

    private static func commonTitle(_ names: [String]) -> String? {
        guard let first = names.first else { return nil }
        var prefix = first
        for name in names.dropFirst() {
            let a = Array(prefix), b = Array(name)
            var i = 0
            while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
            prefix = String(a[..<i])
        }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count == prefix.count { return trimmed }
        // Keep whole words when the common text ends inside a word.
        if let space = prefix.lastIndex(where: { $0.isWhitespace }) {
            let word = String(prefix[..<space]).trimmingCharacters(in: .whitespacesAndNewlines)
            return word.isEmpty ? nil : word
        }
        return trimmed
    }

    /// The closest known window for each independent allowance. Equal readings keep the first in detail order.
    /// Flat plans (kind "plan") belong with the subscriptions, not with pay-as-you-go credits.
    var flatPlans: [OCProviderBalance] { balances.filter { $0.kind == .plan } }
    var openScalePlans: [OCProviderBalance] { flatPlans.filter(\.isOpenScalePlan) }
    var credits: [OCProviderBalance] { balances.filter { $0.kind != .plan } }

    /// The worker placement switch appears only when the fallback plugin exposes the setting and two OpenScale plans are connected.
    func offersWorkerPlacement(fallbacks: OCFallbackSettings?, fresh: Bool) -> Bool {
        fresh && fallbacks?.placeOpenScaleWorkers != nil && openScalePlans.count >= 2
    }

    /// The closest known window for each independent allowance. Equal readings keep the first in detail order.
    func summary(accountNames: OCClaudeAccountNames? = nil, now: Date = .now, remaining: Bool = false) -> String? {
        let closest = plans.flatMap { plan -> [(name: String, window: OCPlanUsage.Window)] in
            if let accounts = plan.accounts {
                return accounts.compactMap { account in
                    let title = account.title(using: accountNames)
                    return account.displayWindows(now: now).max { $0.rank < $1.rank }
                        .map { (remaining ? title : String(localized: "\(plan.name) · \(title)"), $0) }
                }
            }
            let windows = remaining && plan.id == "claude-agent"
                ? plan.claudeCombinedWindows(now: now) : plan.windows.filter { $0.hasReading(now: now) }
            let window = windows.max { $0.rank < $1.rank }
            return window.map { [(plan.name, $0)] } ?? []
        }
        let reached = closest.filter { $0.window.reached }.count
        if !remaining && reached > 1 { return String(localized: "Plans at a limit: \(reached)") }
        guard let leading = closest.max(by: { $0.window.rank < $1.window.rank }) else { return nil }
        guard let amount = remaining ? leading.window.amountLeft : leading.window.amount else { return nil }
        return String(localized: "\(leading.name) · \(amount)")
    }

    /// The oldest reading, so the page never looks newer than it is.
    var checkedAt: Date? {
        plans.compactMap { plan in
            if let accounts = plan.accounts { return accounts.compactMap(\.checkedAt).min() }
            return plan.checkedAt
        }.min()
    }
}

/// A previous Plans display, not a source of account access or alert settings.
struct OCUsageDisplayCopy: OCSettingsDisplaySnapshot {
    private let reading: OCValue

    init(_ limits: OCUsageLimits?) {
        guard let limits else { reading = .null; return }
        let plans = limits.plans.map { plan -> OCValue in
            var row: OCValue = ["provider": .string(plan.id), "name": .string(plan.name), "readable": .bool(plan.isReadable)]
            // An ordinal isn't an account identity. Don't keep its readings, names, or account IDs on disk.
            guard plan.id != "claude-agent" else { return row }
            row["usedBy"] = .array(plan.models.map(OCValue.string))
            row["checkedAt"] = Self.timestamp(plan.checkedAt)
            row["windows"] = .array(plan.windows.map { window in
                var values: OCValue = ["id": .string(window.id), "label": window.label.map(OCValue.string) ?? .null,
                    "percent": window.percent.map { .number(Decimal($0)) } ?? .null,
                    "reached": .bool(window.reached), "resetAt": Self.timestamp(window.resetsAt)]
                if let pace = window.pace { values["pace"] = pace.native }
                return values
            })
            row["credits"] = ["has": .bool(plan.hasCredits), "left": plan.creditsLeft.map { .number(Decimal($0)) } ?? .null]
            return row
        }
        let balances = limits.balances.map { balance -> OCValue in
            [
                "provider": .string(balance.id), "name": .string(balance.name),
                "kind": .string(balance.kind.rawValue), "state": .string(balance.state.rawValue),
                "balance": balance.balance.map { money -> OCValue in
                    ["left": .number(Decimal(money.left)), "currency": .string(money.currency)]
                } ?? .null,
                "group": balance.group.map(OCValue.string) ?? .null,
                "plan": balance.planName.map { name -> OCValue in ["name": .string(name)] } ?? .null,
                "note": balance.note.map(OCValue.string) ?? .null,
                "usage": balance.usage?.native(includeLive: false) ?? .null,
                "billingUrl": balance.billingURL.map { .string($0.absoluteString) } ?? .null,
                "checkedAt": Self.timestamp(balance.checkedAt),
            ]
        }
        reading = ["providers": .array(plans), "alerts": .bool(limits.alerts), "balances": .array(balances)]
    }

    var limits: OCUsageLimits? { OCUsageLimits(reading) }

    private static func timestamp(_ value: Date?) -> OCValue {
        value.map { .number(Decimal($0.timeIntervalSince1970 * 1_000)) } ?? .null
    }
}

/// The open provider page can read again without letting an earlier access choice publish.
struct OCClaudeAccountReads {
    struct Access: Equatable {
        let server: UUID
        let directory: String
        let credential: String
        let revision: UInt64?
    }

    struct Request: Equatable {
        let access: Access
        let update: UInt64?
        let retry: Int
    }

    struct Snapshot {
        let access: Access
        let accounts: [OCPlanUsage.Account]
        var plan: OCPlanUsage?
        var failed = false
    }

    private var snapshot: Snapshot?

    func visible(for access: Access) -> Snapshot? {
        guard snapshot?.access == access else { return nil }
        return snapshot
    }

    mutating func finish(_ accounts: [OCPlanUsage.Account]?, plan: OCPlanUsage? = nil, requested: Request, current: Request?) {
        guard !Task.isCancelled, requested == current else { return }
        if let accounts {
            snapshot = Snapshot(access: requested.access, accounts: accounts, plan: plan)
        } else if snapshot?.access == requested.access {
            snapshot?.failed = true
        } else {
            snapshot = Snapshot(access: requested.access, accounts: [], failed: true)
        }
    }
}

struct OCUsageLimitsClient: Sendable {
    static let pluginID = "unbound.limits"
    let api: OCAPI

    /// `fresh` asks the services again. Nil when the server doesn't have the plugin.
    func limits(directory: String, fresh: Bool) async throws -> OCUsageLimits? {
        do {
            return try await read(directory, fresh)
        } catch let error as OCError where error.rpcUnavailable {
            // A folder's first request can arrive before its plugins have started.
            let inventory = try await api.get("/api/plugin", query: OCAPI.location(directory))
            guard case .array(let plugins) = inventory["data"] else {
                throw OCError("OpenCode couldn’t read its plugins.")
            }
            guard plugins.contains(where: { $0["id"].string == Self.pluginID }) else { return nil }
            return try await read(directory, fresh)
        }
    }

    func limits(directory: String, keeping previous: OCUsageLimits?) async -> OCUsageLimits? {
        do { return try await limits(directory: directory, fresh: false) }
        catch { return previous }
    }

    func setAlerts(_ on: Bool, directory: String) async throws {
        guard try await call("updateSettings", ["alerts": .bool(on)], directory)["ok"].bool == true else {
            throw OCError("The alert setting couldn’t be saved.")
        }
    }

    private func read(_ directory: String, _ fresh: Bool) async throws -> OCUsageLimits {
        let input: OCValue = ["fresh": .bool(fresh), "timeZone": .string(TimeZone.current.identifier)]
        guard let limits = OCUsageLimits(try await call("listLimits", input, directory)) else {
            throw OCError("Your usage couldn’t be read.")
        }
        return limits
    }

    private func call(_ method: String, _ input: OCValue, _ directory: String) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/\(Self.pluginID)/\(method)", body: ["input": input],
                           query: OCAPI.location(directory))["output"]
    }
}

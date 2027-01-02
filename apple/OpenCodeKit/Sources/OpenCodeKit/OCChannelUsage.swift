import SwiftUI

/// What a channel and every task under it used. OpenCode counts each conversation on its own.
struct OCUsageTotals: Equatable, Sendable {
    struct Tokens: Equatable, Sendable {
        var input = 0, output = 0, cacheRead = 0, cacheWrite = 0
        var total: Int { [input, output, cacheRead, cacheWrite].reduce(0, Self.sum) }
        /// The part of what the models read that came from the cache.
        var cacheShare: Double? {
            let read = Double(input) + Double(cacheRead) + Double(cacheWrite)
            return read > 0 ? Double(cacheRead) / read : nil
        }

        init() {}

        init(_ value: OCValue) {
            func count(_ value: OCValue) -> Int { max(value.int ?? 0, 0) }
            input = count(value["input"])
            output = Self.sum(count(value["output"]), count(value["reasoning"]))
            cacheRead = count(value["cache"]["read"])
            cacheWrite = count(value["cache"]["write"])
        }

        mutating func add(_ other: Self) {
            input = Self.sum(input, other.input)
            output = Self.sum(output, other.output)
            cacheRead = Self.sum(cacheRead, other.cacheRead)
            cacheWrite = Self.sum(cacheWrite, other.cacheWrite)
        }

        private static func sum(_ a: Int, _ b: Int) -> Int {
            let (value, overflow) = a.addingReportingOverflow(b)
            return overflow ? .max : value
        }
    }

    struct Part: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let tokens: Int
    }

    let tasks: Int
    let tokens: Tokens
    /// The chat itself and its tasks, the largest first.
    let parts: [Part]

    init(channel: OCSession, sessions: [OCSession]) {
        let children = Dictionary(grouping: sessions.filter { $0.parentID != nil }) { $0.parentID ?? "" }
        var seen: Set<String> = [channel.id]
        var waiting = [channel.id]
        var found: [OCSession] = []
        while let id = waiting.popLast() {
            for child in children[id] ?? [] where seen.insert(child.id).inserted {
                found.append(child)
                waiting.append(child.id)
            }
        }
        // The list is newer than the row the page opened with.
        let own = sessions.first { $0.id == channel.id } ?? channel
        var sum = Tokens()
        var parts: [Part] = []
        for session in [own] + found {
            let used = Tokens(session.raw["tokens"])
            sum.add(used)
            if used.total > 0 {
                parts.append(Part(id: session.id, title: session.id == own.id ? String(localized: "This chat itself") : session.displayName,
                                  tokens: used.total))
            }
        }
        tasks = found.count
        tokens = sum
        self.parts = parts.sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.id < $1.id }
    }

    /// 88M, 5.9M, 730K. Short enough to sit beside a name.
    static func short(_ count: Int) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }
}

/// The Usage tab in a channel's settings.
struct OCChannelUsage: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let thread: OCThread
    @AppStorage("unbound.usage.unit") private var unit: OCUsageUnit = .tokens
    @State private var usage: OCProjectUsage?
    @State private var usageTimeZone: TimeZone = .current
    @State private var totals: OCUsageTotals?
    @State private var liveSessionIDs: Set<String>?
    @State private var period: OCUsagePeriod = .week
    @State private var offset = 0
    @State private var customFrom: OCUsageDay?
    @State private var customTo: OCUsageDay?
    @State private var selectedDays: [OCUsageDay]?
    @State private var showAllTasks = false
    @State private var fullness: String?
    @State private var problem: String?
    @State private var loadID = UUID()
    @State private var allowance = OCSettingsFacts()
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    #if os(macOS)
    private static let controlHeight: CGFloat = 34
    #else
    private static let controlHeight: CGFloat = 44
    #endif

    private var directory: String { thread.directory.isEmpty ? (workspace.home ?? "") : thread.directory }

    var body: some View {
        let current = usage.map(snapshot(for:))
        // One view, not a Group: a Group would start the reading once for every section.
        VStack(alignment: .leading, spacing: 20) {
            if let usage, let current {
                periodPicker(for: usage)
                if period == .dates { datePickers(for: current) }
                heroCard(current)
                providersSection(current)
                breakdownSection(current)
                if !current.tasks.isEmpty { tasksSection(taskRows(for: current)) }
            } else if let totals {
                fallbackSections(totals)
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if let problem { OCSettingsProblem(text: problem) { Task { await load() } } }
            linksSection(note: current.map(footerNote(for:)))
        }
        .contentShape(Rectangle())
        .gesture(TapGesture().onEnded { selectedDays = nil }, isEnabled: current?.selectedBucket != nil)
        // Totals move when a reply ends, so read them again then.
        .task(id: Reading(scope: workspace.api.scopeID, sessionID: thread.id,
                          active: phase == .active, updated: thread.session.updatedAt)) {
            if phase == .active { await load() }
        }
        .task(id: allowanceRead) {
            guard let read = allowanceRead?.first else { return }
            let api = workspace.api
            while !Task.isCancelled {
                await allowance.readUsage(api, directory: read.scope.directory, includePlanLimit: false)
                try? await Task.sleep(for: OCUsagePage.interval)
            }
        }
    }

    private struct AllowanceScope: Equatable { let server: UUID; let directory: String }

    private var allowanceRead: [OCCatalogRead<AllowanceScope>]? {
        guard workspace.isOnline, phase == .active, !workspace.catalogs.reloading else { return nil }
        let scope = AllowanceScope(server: workspace.api.scopeID, directory: directory)
        return [OCCatalogChanges.Screen.limits, .connections, .models].map {
            OCCatalogRead(scope: scope, revision: workspace.catalogs.revision($0, in: directory))
        }
    }

    private struct Reading: Hashable { let scope: UUID; let sessionID: String; let active: Bool; let updated: Date? }
    private struct TaskListRow: Identifiable { let id, title, value: String; let canOpen: Bool }

    private var customRange: (from: OCUsageDay, to: OCUsageDay)? {
        customFrom.flatMap { from in customTo.map { (from: from, to: $0) } }
    }

    private func snapshot(for usage: OCProjectUsage) -> OCUsageSnapshot {
        OCUsageSnapshot(usage: usage, sessionID: thread.id, period: period, offset: offset,
                        customRange: customRange, selectedDays: selectedDays, unit: unit, timeZone: usageTimeZone)
    }

    // MARK: Period and dates

    private func periodPicker(for usage: OCProjectUsage) -> some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 2) { ForEach(OCUsagePeriod.allCases) { periodButton($0, usage: usage, singleLine: true) } }
            }
            VStack(spacing: 4) {
                HStack(spacing: 4) { periodButton(.week, usage: usage, singleLine: false); periodButton(.month, usage: usage, singleLine: false) }
                HStack(spacing: 4) { periodButton(.all, usage: usage, singleLine: false); periodButton(.dates, usage: usage, singleLine: false) }
            }
        }
        .padding(3)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Period"))
    }

    private func periodButton(_ option: OCUsagePeriod, usage: OCProjectUsage, singleLine: Bool) -> some View {
        let selected = period == option
        return Button {
            guard period != option else { return }
            period = option; offset = 0; selectedDays = nil
            if option == .dates, customFrom == nil || customTo == nil {
                let range = OCUsageSnapshot.defaultCustomRange(for: usage, timeZone: usageTimeZone)
                (customFrom, customTo) = (range.from, range.to)
            }
        } label: {
            Text(verbatim: option.title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? palette.ink : palette.muted)
                .lineLimit(singleLine ? 1 : nil)
                .fixedSize(horizontal: singleLine, vertical: true)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: Self.controlHeight)
                .background(selected ? (scheme == .dark ? palette.ink.opacity(0.14) : palette.surface) : .clear, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .shadow(color: selected ? .black.opacity(scheme == .dark ? 0.25 : 0.08) : .clear, radius: 2, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("usage.period." + option.rawValue)
    }

    private func datePickers(for snapshot: OCUsageSnapshot) -> some View {
        let calendar = OCUsageDay.calendar(in: snapshot.timeZone)
        let minDay = snapshot.firstDay ?? snapshot.lastDay, maxDay = snapshot.lastDay
        let fromDay = snapshot.buckets.first?.days.first ?? minDay
        let toDay = snapshot.buckets.last?.days.last ?? fromDay
        let fromCard = dateField(String(localized: "From"), range: minDay.date(in: calendar)...toDay.date(in: calendar),
                                 timeZone: snapshot.timeZone, id: "usage.date.from", selection: Binding(
            get: { fromDay.date(in: calendar) },
            set: {
                customFrom = min(max(OCUsageDay($0, in: calendar), minDay), toDay)
                customTo = toDay
                selectedDays = nil
            }
        ))
        let toCard = dateField(String(localized: "To"), range: fromDay.date(in: calendar)...maxDay.date(in: calendar),
                               timeZone: snapshot.timeZone, id: "usage.date.to", selection: Binding(
            get: { toDay.date(in: calendar) },
            set: {
                customFrom = fromDay
                customTo = max(min(OCUsageDay($0, in: calendar), maxDay), fromDay)
                selectedDays = nil
            }
        ))
        return ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize { HStack(spacing: 10) { fromCard; toCard } }
            VStack(spacing: 10) { fromCard; toCard }
        }
    }

    private func dateField(_ title: String, range: ClosedRange<Date>, timeZone: TimeZone, id: String,
                           selection: Binding<Date>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.caption).foregroundStyle(palette.muted).accessibilityHidden(true)
            DatePicker(title, selection: selection, in: range, displayedComponents: .date)
                .labelsHidden().datePickerStyle(.compact)
                .environment(\.timeZone, timeZone)
                .accessibilityLabel(title).accessibilityIdentifier(id)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 14)
    }

    // MARK: Hero card

    private func heroCard(_ snapshot: OCUsageSnapshot) -> some View {
        OCSettingsCard {
            VStack(alignment: .leading, spacing: 12) {
                heroHeader(snapshot)
                if let estimate = snapshot.openRouterEstimate {
                    let value = OCUsageFormat.money(estimate)
                    Text("OpenRouter estimate: \(value)")
                        .font(.subheadline).foregroundStyle(palette.muted).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("usage.openrouter.total")
                }
                OCUsageChart(snapshot: snapshot, selectedDays: $selectedDays)
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
        }
    }

    @ViewBuilder private func heroHeader(_ snapshot: OCUsageSnapshot) -> some View {
        let rangeText = snapshot.rangeLabel(), tokensText = OCUsageFormat.tokens(snapshot.totalTokens)
        let costText = OCUsageFormat.money(snapshot.totalCost), isCost = unit == .cost
        let primaryValue = isCost ? costText : tokensText
        let primarySuffix = isCost ? String(localized: "at API prices") : String(localized: "tokens")
        let secondary = isCost ? String(localized: "\(tokensText) tokens") : String(localized: "\(costText) at API prices")

        let total = swapButton {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: rangeText).font(.subheadline).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        primaryAmount(primaryValue).fixedSize()
                        primaryUnit(primarySuffix).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 0) { primaryAmount(primaryValue); primaryUnit(primarySuffix) }
                }
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.arrow.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
                    Text(verbatim: secondary).fixedSize(horizontal: false, vertical: true)
                }
                .font(.subheadline).foregroundStyle(palette.muted).monospacedDigit()
            }
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .accessibilityLabel(isCost ? String(localized: "\(costText) at API prices, \(rangeText)")
                            : String(localized: "\(tokensText) tokens, \(rangeText)"))
        .accessibilityIdentifier("usage.total.swap")

        let arrows = HStack(spacing: 0) {
            arrowButton("chevron.left", label: String(localized: "Earlier"), enabled: snapshot.canGoEarlier, id: "usage.earlier") {
                offset = snapshot.offset + 1; selectedDays = nil
            }
            arrowButton("chevron.right", label: String(localized: "Later"), enabled: snapshot.canGoLater, id: "usage.later") {
                offset = max(0, snapshot.offset - 1); selectedDays = nil
            }
        }

        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) { total; if period.hasArrows { arrows } }
        } else {
            HStack(alignment: .center, spacing: 4) { total; if period.hasArrows { arrows } }
        }
    }

    /// Every amount on the page switches the whole page between tokens and API cost, except a task's, which opens the task.
    private func swapButton<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Button { unit = unit == .cost ? .tokens : .cost } label: { label().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityHint(unit == .cost ? String(localized: "Shows tokens") : String(localized: "Shows API cost"))
    }

    private func primaryAmount(_ text: String) -> some View {
        Text(verbatim: text).font(.largeTitle.bold()).monospacedDigit().foregroundStyle(palette.ink)
            .lineLimit(1).minimumScaleFactor(0.6)
    }

    private func primaryUnit(_ text: String) -> some View {
        Text(verbatim: text).font(.callout.weight(.medium)).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func arrowButton(_ symbol: String, label: String, enabled: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold))
                .foregroundStyle(enabled ? palette.ink : palette.muted.opacity(0.5))
                .frame(minWidth: 44, minHeight: Self.controlHeight).contentShape(Circle())
        }
        .buttonStyle(.plain).disabled(!enabled).accessibilityLabel(label).accessibilityIdentifier(id)
    }

    // MARK: Providers, breakdown, tasks and links

    private func providersSection(_ snapshot: OCUsageSnapshot) -> some View {
        let note = snapshot.unit == .cost && snapshot.openRouterEstimate != nil
            ? String(localized: "Not a bill. OpenRouter estimates aren’t included in the API price total.")
            : snapshot.unit.providersNote
        return OCSettingsGroup(String(localized: "Providers and models"), note: note) {
            if snapshot.providers.isEmpty {
                Text(String(localized: "Nothing used in this period"))
                    .font(.body.weight(.semibold)).foregroundStyle(palette.muted)
                    .padding(.horizontal, 16).padding(.vertical, 14).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(snapshot.providers) { providerBlock($0, total: snapshot.activeTotal) }
            }
        }
    }

    private func providerBlock(_ provider: OCUsageSnapshot.ProviderSummary, total: Double) -> some View {
        // The rows touch, so a tap between two of them still switches.
        VStack(alignment: .leading, spacing: 0) {
            usageRow(value: provider.value, total: total, priced: provider.hasPricedModel, emphasized: true) {
                Text(verbatim: provider.name).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("usage.provider." + provider.id)
            ForEach(provider.models) { model in
                usageRow(value: model.value, total: total, priced: model.priced, emphasized: false, estimate: model.openRouterEstimate) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(OCUsagePalette.color(model.color, scheme: scheme)).frame(width: 12, height: 12)
                            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }.accessibilityHidden(true)
                        Text(verbatim: model.name).font(.callout).foregroundStyle(palette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func usageRow<Name: View>(value: Double, total: Double, priced: Bool, emphasized: Bool, estimate: Double? = nil,
                                      @ViewBuilder name: () -> Name) -> some View {
        swapButton {
            splitRow(leading: name) {
                if unit == .cost, let estimate {
                    VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                        Text(verbatim: OCUsageFormat.money(estimate)).font(.callout).monospacedDigit()
                        Text("OpenRouter estimate").font(.caption)
                    }
                    .foregroundStyle(palette.muted)
                } else if unit == .cost && !priced {
                    Text(String(localized: "No API price")).font(.callout).foregroundStyle(palette.muted)
                } else {
                    amountPair(OCUsageFormat.amount(value, unit: unit),
                               share: OCUsageFormat.percent(value, of: total), emphasized: emphasized)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .accessibilityElement(children: .combine)
        }
    }

    /// The amount stays at the right edge, and a long name wraps beside it. At the largest text sizes it goes below the name.
    @ViewBuilder private func splitRow<L: View, T: View>(@ViewBuilder leading: () -> L, @ViewBuilder trailing: () -> T) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) { leading(); trailing() }
                .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                leading().frame(maxWidth: .infinity, alignment: .leading)
                trailing().fixedSize()
            }
            .multilineTextAlignment(.leading)
        }
    }

    private func amountPair(_ amount: String, share: String, emphasized: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: amount).font(emphasized ? .callout.weight(.semibold) : .callout)
                .foregroundStyle(emphasized ? palette.ink : palette.muted)
            Text(verbatim: share).font(.callout).foregroundStyle(palette.muted)
                .frame(minWidth: typeSize.isAccessibilitySize ? nil : 42, alignment: .trailing)
        }
        .monospacedDigit()
    }

    private func breakdownSection(_ snapshot: OCUsageSnapshot) -> some View {
        OCSettingsGroup(String(localized: "Breakdown")) {
            swapButton { figure(String(localized: "New input"), OCUsageFormat.amount(snapshot.breakdown.input, unit: unit)) }
            swapButton { figure(String(localized: "Output"), OCUsageFormat.amount(snapshot.breakdown.output, unit: unit)) }
            swapButton { figure(String(localized: "Cache write"), OCUsageFormat.amount(snapshot.breakdown.cacheWrite, unit: unit)) }
            swapButton { figure(String(localized: "Cache read"), OCUsageFormat.amount(snapshot.breakdown.cacheRead, unit: unit)) }
        }
    }

    private func taskRows(for snapshot: OCUsageSnapshot) -> [TaskListRow] {
        snapshot.tasks.map { task in
            let value = OCUsageFormat.amount(task.value, unit: unit) + " · " + OCUsageFormat.percent(task.value, of: snapshot.activeTotal)
            let canOpen = !task.isCurrentChat && Self.canOpenTask(task.id, liveSessionIDs: liveSessionIDs)
            return TaskListRow(id: task.id, title: task.title, value: value, canOpen: canOpen)
        }
    }

    private func tasksSection(_ rows: [TaskListRow]) -> some View {
        let visible = showAllTasks ? rows : Array(rows.prefix(5))
        return OCSettingsGroup(String(localized: "What used the most")) {
            ForEach(visible) { row in
                if row.canOpen {
                    Button { openTask(row.id) } label: { taskLine(row) }
                        .buttonStyle(.plain).accessibilityIdentifier("usage.task." + row.id)
                } else {
                    taskLine(row)
                        .accessibilityIdentifier("usage.task." + row.id)
                }
            }
            if rows.count > 5 {
                Button { withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { showAllTasks.toggle() } } label: {
                    Text(showAllTasks ? String(localized: "Show fewer") : String(localized: "Show all \(rows.count)"))
                        .font(.body).foregroundStyle(palette.info)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .padding(.horizontal, 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("usage.tasks.toggle")
            }
        }
    }

    private func taskLine(_ row: TaskListRow) -> some View {
        HStack(spacing: 12) {
            splitRow {
                Text(verbatim: row.title).font(.body).foregroundStyle(palette.ink).fixedSize(horizontal: false, vertical: true)
            } trailing: {
                Text(verbatim: row.value).font(.callout).foregroundStyle(palette.muted).monospacedDigit()
            }
            // A non-openable row still reserves the same chevron space so all amounts line up.
            Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                .opacity(row.canOpen ? 1 : 0).accessibilityHidden(true)
        }
        .padding(.horizontal, 16).padding(.vertical, 11).frame(minHeight: 50)
        .contentShape(Rectangle()).accessibilityElement(children: .combine)
    }

    private func linksSection(note: String?) -> some View {
        OCSettingsGroup(note: note) {
            NavigationLink {
                OCUsagePage(api: workspace.api, directory: directory, serverName: app.server.name,
                            initialLimits: allowance.usage(in: directory, server: workspace.api.scopeID)?.limits).ocEscapeGoesBack()
            } label: {
                OCSettingsLine(title: String(localized: "Plans and limits"),
                               value: OCSettingsFacts.Usage.label(allowance.usage(in: directory, server: workspace.api.scopeID),
                                                                  online: workspace.isOnline))
            }
                .buttonStyle(.plain).accessibilityIdentifier("channel.settings.limits")
            NavigationLink {
                OCProjectPage(app: app, workspace: workspace, thread: thread, route: .context).ocEscapeGoesBack()
            } label: { OCSettingsLine(title: String(localized: "Chat context"), value: fullness) }
                .buttonStyle(.plain).accessibilityIdentifier("channel.settings.usage")
        }
    }

    private func footerNote(for snapshot: OCUsageSnapshot) -> String {
        if let since = snapshot.sinceLabel() {
            return String(localized: "Tokens since \(since), tasks included. Plans don’t say how much of them one project used.")
        }
        return String(localized: "Plans don’t say how much of them one project used.")
    }

    // MARK: Fallback without the usage plugin

    @ViewBuilder private func fallbackSections(_ totals: OCUsageTotals) -> some View {
        OCSettingsGroup {
            figure(String(localized: "Tasks"), totals.tasks.formatted())
            figure(String(localized: "Total tokens"), OCUsageTotals.short(totals.tokens.total))
            if let share = totals.tokens.cacheShare {
                figure(String(localized: "Read from cache"), share.formatted(.percent.precision(.fractionLength(0))))
            }
        }
        if totals.tokens.total > 0 {
            OCSettingsGroup(String(localized: "Breakdown")) { breakdown(totals.tokens) }
            tasksSection(totals.parts.map { part in
                TaskListRow(id: part.id, title: part.title,
                            value: OCUsageTotals.short(part.tokens) + " · " + OCUsageFormat.percent(Double(part.tokens), of: Double(totals.tokens.total)),
                            canOpen: part.id != thread.id)
            })
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        OCSettingsLine(title: title, value: value, indicator: nil).monospacedDigit()
    }

    private func breakdown(_ tokens: OCUsageTotals.Tokens) -> some View {
        let kinds: [(name: String, color: Color, count: Int)] = [
            (String(localized: "New input"), palette.channelTint("blue"), tokens.input),
            (String(localized: "Output"), palette.channelTint("orange"), tokens.output),
            (String(localized: "Cache write"), palette.channelTint("teal"), tokens.cacheWrite),
            (String(localized: "Cache read"), palette.channelTint("yellow"), tokens.cacheRead),
        ]
        return VStack(alignment: .leading, spacing: 12) {
            GeometryReader { proxy in
                let shown = kinds.filter { $0.count > 0 }
                // Even the smallest part stays visible.
                let least: CGFloat = 4, gap: CGFloat = 2
                let room = max(0, proxy.size.width - CGFloat(shown.count) * least - CGFloat(max(shown.count - 1, 0)) * gap)
                HStack(spacing: gap) {
                    ForEach(shown, id: \.name) { kind in
                        kind.color.frame(width: least + room * CGFloat(Double(kind.count) / Double(max(tokens.total, 1))))
                    }
                }
            }
            .frame(height: 10).clipShape(Capsule()).accessibilityHidden(true)
            ForEach(kinds, id: \.name) { kind in
                HStack(spacing: 9) {
                    Circle().fill(kind.color).frame(width: 10, height: 10).accessibilityHidden(true)
                    Text(verbatim: kind.name).foregroundStyle(palette.ink)
                    Spacer(minLength: 8)
                    Text(verbatim: OCUsageTotals.short(kind.count)).font(.callout).foregroundStyle(palette.muted).monospacedDigit()
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(16)
    }

    // MARK: Actions and loading

    private func openTask(_ id: String) {
        guard Self.canOpenTask(id, liveSessionIDs: liveSessionIDs) else { return }
        app.dismissPanel()
        // `openTask` leaves an archived task alone, so that one opens like any other chat.
        if let record = workspace.taskDirectory?.tasks.first(where: { $0.id == id && $0.session.archivedAt == nil }) {
            app.releaseReaderChat(in: room)
            workspace.openTask(record, fromBoard: false)
            app.uncoverChat(in: room)
            if app.tab != .tasks { app.tab = .chat }
            return
        }
        Task {
            await workspace.open(id)
            guard !Task.isCancelled, app.workspace === workspace, workspace.activeID == id else { return }
            app.releaseReaderChat(in: room)
            app.uncoverChat(in: room)
            app.tab = .chat
        }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        let id = UUID()
        loadID = id
        async let window: Void = readFullness(id)
        await readUsage(id)
        await window
    }

    nonisolated static func canPublishLoad(_ id: UUID, latest: UUID) -> Bool {
        id == latest && !Task.isCancelled
    }

    nonisolated static func canOpenTask(_ id: String, liveSessionIDs: Set<String>?) -> Bool {
        liveSessionIDs?.contains(id) == true
    }

    /// Its page says why when this can't be read.
    private func readFullness(_ id: UUID) async {
        let state = OCSessionUsageState(api: workspace.api, sessionID: thread.id)
        await state.load()
        guard Self.canPublishLoad(id, latest: loadID) else { return }
        fullness = state.usage?.summary ?? String(localized: "Usage couldn’t be read right now")
    }

    private func readUsage(_ id: UUID) async {
        let client = workspace.client, api = workspace.api, sessionID = thread.id, folder = directory, timeZone = TimeZone.current
        do {
            let (hasReport, sessions) = try await Self.readReportAndSessions(
                report: { try await OCProjectUsageClient(api: api).usage(sessionID: sessionID, directory: folder, timeZone: timeZone) },
                sessions: { await Self.fetchSessions(client) },
                publishReport: { fetched in
                    guard Self.canPublishLoad(id, latest: loadID) else { return }
                    liveSessionIDs = nil
                    selectedDays = OCUsageSnapshot.selectionAfterRefresh(
                        selectedDays, in: fetched, period: period, offset: offset, customRange: customRange, timeZone: timeZone
                    )
                    usage = fetched; usageTimeZone = timeZone; totals = nil; problem = nil
                }
            )
            guard Self.canPublishLoad(id, latest: loadID) else { return }
            if !hasReport {
                selectedDays = nil
                usage = nil
            }
            let rows = try sessions.get()
            liveSessionIDs = Set(rows.map(\.id))
            if !hasReport { totals = OCUsageTotals(channel: thread.session, sessions: rows) }
            problem = nil
        } catch {
            if Self.canPublishLoad(id, latest: loadID) { problem = OCServerSelection.explain(error) }
        }
    }

    @MainActor
    static func readReportAndSessions(
        report: @MainActor () async throws -> OCProjectUsage?,
        sessions: @escaping @Sendable () async -> Result<[OCSession], any Error>,
        publishReport: @MainActor (OCProjectUsage) -> Void
    ) async throws -> (hasReport: Bool, sessions: Result<[OCSession], any Error>) {
        async let sessionsResult = sessions()
        let fetched = try await report()
        if let fetched { publishReport(fetched) }
        return (fetched != nil, await sessionsResult)
    }

    private nonisolated static func fetchSessions(_ client: OCSessionClient) async -> Result<[OCSession], any Error> {
        do { return .success(try await OCTaskDirectory.sessions(client, archived: nil)) }
        catch { return .failure(error) }
    }
}

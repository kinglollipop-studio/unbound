import SwiftUI

/// What is left on each connected subscription, and what happens near the end.
struct OCUsagePage: View {
    let api: OCAPI
    let directory: String
    var serverName: String? = nil
    var initialLimits: OCUsageLimits? = nil

    static let interval = Duration.seconds(30)

    var body: some View {
        OCUsageForm(api: api, directory: directory, serverName: serverName, initialLimits: initialLimits)
            .id(Scope(server: api.scopeID, directory: directory))
    }

    private struct Scope: Hashable {
        let server: UUID
        let directory: String
    }

    struct Reads {
        private var latest = UUID()
        private var refreshing = false

        mutating func begin(fresh: Bool, after cached: UUID? = nil) -> UUID? {
            guard fresh || !refreshing else { return nil }
            if let cached, !canPublish(cached) { return nil }
            latest = UUID()
            refreshing = fresh
            return latest
        }

        mutating func finish(_ id: UUID) {
            if id == latest { refreshing = false }
        }

        func canPublish(_ id: UUID) -> Bool {
            id == latest && !Task.isCancelled
        }
    }
}

private struct OCUsageForm: View {
    let api: OCAPI
    let directory: String
    let serverName: String?

    @Environment(\.duetPalette) private var palette
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @Environment(\.ocSettingsJump) private var jump
    @State private var limits: OCUsageLimits?
    @State private var names: AccountNames?
    @State private var namesRetry = 0
    @State private var now = Date.now
    @State private var fallbacks: OCFallbackSettings?
    @State private var limitsFresh = false
    @State private var fallbackFresh = false
    @State private var copyChecked = false
    @State private var alerts = true
    @State private var placementOverride: Bool?
    @State private var placementError: String?
    @State private var missing = false
    @State private var saving = false
    @State private var reads = OCUsagePage.Reads()
    @State private var error: String?

    init(api: OCAPI, directory: String, serverName: String? = nil, initialLimits: OCUsageLimits? = nil) {
        self.api = api
        self.directory = directory
        self.serverName = serverName
        _limits = State(initialValue: initialLimits)
        _alerts = State(initialValue: initialLimits?.alerts ?? true)
    }

    private var limitsCopyKey: OCSettingsDisplayCopies.Key { api.settingsCopyKey(surface: "plans", directory: directory) }
    private var fallbackCopyKey: OCSettingsDisplayCopies.Key { api.settingsCopyKey(surface: "plans-policy", directory: directory) }

    private struct NameRead: Equatable {
        let server: UUID
        let retry: Int
    }

    private struct AccountNames {
        let server: UUID
        let directory: String
        var fileDirectory: String?
        var values: OCClaudeAccountNames?
        /// False only while the first read is still under way.
        var namesKnown: Bool
    }

    private var namesRead: OCCatalogRead<NameRead>? {
        guard catalogs?.reloading != true else { return nil }
        let config = names?.server == api.scopeID && names?.directory == directory ? names?.fileDirectory : nil
        return OCCatalogRead(scope: NameRead(server: api.scopeID, retry: namesRetry),
                             revision: catalogs?.revision(.models, in: directory, including: config))
    }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Plans and limits"), anchorReady: anchorReady) {
            VStack(alignment: .leading, spacing: 19) {
                if let limits {
                    plans(limits)
                    options
                } else if missing {
                    ContentUnavailableView("Usage isn’t set up", systemImage: "chart.bar",
                                           description: Text("The Unbound Limits plugin isn’t on this server yet."))
                } else if copyChecked, error == nil {
                    ProgressView("Checking your subscriptions…").frame(maxWidth: .infinity).padding(.vertical, 24)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(palette.warn)
                        .accessibilityIdentifier("usage.error")
                }
            }
        }
        .ocProjectDoneToolbar(disabled: saving)
        .refreshable {
            await load(fresh: true)
            if !Task.isCancelled { namesRetry &+= 1 }
        }
        .task(id: limitsCopyKey) { await showSavedCopies() }
        .task(id: limitsCopyKey) { await poll() }
        .task(id: namesRead) { [namesRead] in
            guard let namesRead, namesRead == self.namesRead else { return }
            let previous = names?.server == api.scopeID && names?.directory == directory ? names : nil
            let known = previous?.namesKnown ?? false
            names = AccountNames(server: api.scopeID, directory: directory, fileDirectory: previous?.fileDirectory,
                                 values: known ? previous?.values : nil, namesKnown: known)
            do {
                let file = try await OCGlobalConfig(api: api).file()
                let config = try file.document.value
                guard !Task.isCancelled, namesRead == self.namesRead else { return }
                names = AccountNames(server: api.scopeID, directory: directory, fileDirectory: file.directory,
                                     values: OCClaudeAccountNames(config), namesKnown: true)
            } catch {
                guard !Task.isCancelled, namesRead == self.namesRead else { return }
                names = AccountNames(server: api.scopeID, directory: directory, fileDirectory: previous?.fileDirectory,
                                     values: known ? previous?.values : nil, namesKnown: true)
            }
        }
    }

    private var anchorReady: Bool {
        guard limits != nil else { return false }
        return jump?.row != "models.fallback.planLimit" || fallbacks?.offersPlanLimit == true
    }

    @ViewBuilder private func plans(_ limits: OCUsageLimits) -> some View {
        let planGroups = limits.planGroups
        let creditGroups = limits.creditOnlyGroups
        VStack(alignment: .leading, spacing: 19) {
            if limits.plans.isEmpty && planGroups.isEmpty {
                if creditGroups.isEmpty {
                    ContentUnavailableView("No subscriptions", systemImage: "chart.bar",
                                           description: Text("Subscriptions you sign in to under Connections appear here. Paid API keys have no limit to show."))
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    let state = names?.server == api.scopeID && names?.directory == directory ? names : nil
                    ForEach(limits.plans) {
                        OCPlanUsageCard(plan: $0, accountNames: state?.values, namesKnown: state?.namesKnown ?? false, now: now)
                    }
                    let offersPlacement = limits.offersWorkerPlacement(fallbacks: fallbacks, fresh: fallbackFresh)
                    ForEach(planGroups) { group in
                        if group.plans.count == 1 && group.rows.count == 1, let plan = group.plans.first {
                            OCFlatPlanUsageCard(balance: plan, fresh: limitsFresh)
                        } else {
                            let placement: OCProviderPlacement? = offersPlacement && group.plans.filter(\.isOpenScalePlan).count >= 2
                                ? OCProviderPlacement(
                                    binding: Binding {
                                        placementOverride ?? fallbacks?.placeOpenScaleWorkers ?? false
                                    } set: { setPlacement($0) },
                                    error: placementError,
                                    enabled: fallbackFresh && !saving)
                                : nil
                            OCProviderUsageGroupCard(group: group, fresh: limitsFresh, placement: placement)
                        }
                    }
                    if !limits.plans.isEmpty, let checked = limits.checkedAt {
                        Text("\(checkedText(checked, now: now)) Unbound also reads usage as replies come in.")
                            .font(.footnote).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                    }
                    if !limitsFresh {
                        Text("Previous reading").font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 14)
                    }
                }
            }
            if !creditGroups.isEmpty {
                OCSettingsGroup(String(localized: "API credits")) {
                    ForEach(creditGroups) { group in
                        if group.rows.count == 1, let row = group.rows.first {
                            OCProviderBalanceRow(balance: row)
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: group.name).font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 16).padding(.top, 8)
                                ForEach(group.rows) { row in
                                    OCProviderBalanceRow(balance: row)
                                }
                            }
                        }
                    }
                }
                .accessibilityIdentifier("usage.balances")
            }
        }
    }

    private var options: some View {
        OCSettingsGroup(serverName.map { String(localized: "On \($0)") },
                        note: fallbacks.flatMap { $0.offersPlanLimit ? $0.planLimit.note : nil }) {
            OCSettingsSwitch(title: String(localized: "Usage alerts"), note: String(localized: "Once at 95% and again at 100%"),
                             isOn: Binding { alerts } set: { setAlerts($0) }, id: "usage.alerts")
                .disabled(!limitsFresh)
                .id("usage.alerts")
            if let fallbacks, fallbacks.offersPlanLimit {
                OCPlanLimitMenu(choice: Binding { fallbacks.planLimit } set: { setPlanLimit($0, after: fallbacks) })
                    .disabled(!fallbackFresh)
                    .id("models.fallback.planLimit")
            }
        }
        .disabled(saving)
    }

    private func checkedText(_ date: Date, now: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return String(localized: "Checked just now.") }
        return String(localized: "Checked \(date.formatted(.relative(presentation: .numeric))).")
    }

    private func showSavedCopies() async {
        let copies = OCSettingsDisplayCopies.shared
        let copy = await copies.load(OCUsageDisplayCopy.self, for: limitsCopyKey)
        guard !Task.isCancelled else { return }
        if !limitsFresh, limits == nil, let copy {
            let previous = copy.limits
            limits = previous
            missing = previous == nil
            alerts = previous?.alerts ?? alerts
        }
        copyChecked = true
        let policy = await copies.load(OCFallbackSettingsCopy.self, for: fallbackCopyKey)
        if !Task.isCancelled, !fallbackFresh, fallbacks == nil { fallbacks = policy?.settings }
    }

    private func poll() async {
        // Shows what the server already knows, then what the services say now.
        if !Task.isCancelled, !saving, let cached = reads.begin(fresh: false) {
            let succeeded = await loadLimits(fresh: false, id: cached)
            reads.finish(cached)
            await load(fresh: true, after: (cached, succeeded))
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: OCUsagePage.interval)
            if !Task.isCancelled {
                now = .now
                await load(fresh: false)
            }
        }
    }

    private func load(fresh: Bool, after cached: (id: UUID, succeeded: Bool)? = nil) async {
        guard !Task.isCancelled, !saving, let id = reads.begin(fresh: fresh, after: cached?.id) else { return }
        defer { reads.finish(id) }
        if cached?.succeeded == true {
            // The cached answer is already visible. Read policy once, alongside the fresh limits,
            // so it can neither block the new reading nor depend on it succeeding.
            async let policy: Void = loadFallbacks(id)
            _ = await loadLimits(fresh: fresh, id: id)
            await policy
        } else if await loadLimits(fresh: fresh, id: id) {
            await loadFallbacks(id)
        }
    }

    private func loadLimits(fresh: Bool, id: UUID) async -> Bool {
        let copies = OCSettingsDisplayCopies.shared, key = limitsCopyKey
        let ticket = await copies.begin(for: key)
        defer { if let ticket { Task { await copies.cancel(ticket) } } }
        do {
            let found = try await OCUsageLimitsClient(api: api).limits(directory: directory, fresh: fresh)
            guard reads.canPublish(id) else { return false }
            now = .now
            limits = found
            limitsFresh = true
            missing = found == nil
            alerts = found?.alerts ?? alerts
            error = nil
            if let ticket { await copies.save(OCUsageDisplayCopy(found), for: key, ticket: ticket) }
            return true
        } catch {
            if reads.canPublish(id) {
                self.error = error.localizedDescription
                // Live agent counts are only shown with a current reading, never from a stale one.
                limitsFresh = false
            }
            return false
        }
    }

    private func loadFallbacks(_ id: UUID, clearPlacementError: Bool = true) async {
        guard reads.canPublish(id) else { return }
        let copies = OCSettingsDisplayCopies.shared, key = fallbackCopyKey
        let ticket = await copies.begin(for: key)
        defer { if let ticket { Task { await copies.cancel(ticket) } } }
        // Without the fallback plugin there is no pause to choose; a failed read leaves the last answer in place.
        do {
            let choices = try await OCFallbackClient(api: api).settings(directory: directory)
            if reads.canPublish(id) {
                fallbacks = choices
                fallbackFresh = true
                if clearPlacementError { placementError = nil }
                if let ticket { await copies.save(OCFallbackSettingsCopy(choices), for: key, ticket: ticket) }
            }
        } catch { }
    }

    private func setAlerts(_ on: Bool) {
        guard limitsFresh, !saving else { return }
        let before = alerts
        alerts = on
        save { try await OCUsageLimitsClient(api: api).setAlerts(on, directory: directory) } undo: { alerts = before }
    }

    private func setPlanLimit(_ choice: OCPlanLimit, after current: OCFallbackSettings) {
        guard fallbackFresh, !saving, current == fallbacks else { return }
        save { fallbacks = try await OCFallbackClient(api: api).setPlanLimit(choice, after: current, directory: directory) }
    }

    private func setPlacement(_ on: Bool) {
        guard fallbackFresh, !saving, let current = fallbacks, let offered = current.placeOpenScaleWorkers, offered != on else { return }
        placementOverride = on
        saving = true
        // A read that began before a save could bring back the old choice.
        reads = OCUsagePage.Reads()
        error = nil
        Task {
            do {
                fallbacks = try await OCFallbackClient(api: api).setOpenScalePlacement(on, after: current, directory: directory)
                placementOverride = nil
                placementError = nil
            } catch {
                let message = error.localizedDescription
                placementOverride = nil
                // A failed or conflicting save may have moved the server revision; reload it before the next tap.
                if let latest = try? await OCFallbackClient(api: api).settings(directory: directory) {
                    fallbacks = latest
                    fallbackFresh = true
                }
                placementError = message
            }
            saving = false
        }
    }

    private func save(_ work: @escaping () async throws -> Void, undo: @escaping () -> Void = {}) {
        saving = true
        // A read that began before a save could bring back the old choice.
        reads = OCUsagePage.Reads()
        error = nil
        Task {
            do { try await work() } catch {
                let message = error.localizedDescription
                undo()
                self.error = message
            }
            saving = false
        }
    }
}

struct OCPlanUsageCard: View {
    let plan: OCPlanUsage
    let accountNames: OCClaudeAccountNames?
    var namesKnown = true
    let now: Date
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: plan.name).font(.headline).accessibilityAddTraits(.isHeader)
                if let usedBy = plan.usedBy {
                    Text(verbatim: usedBy).font(.footnote).foregroundStyle(palette.muted)
                }
            }
            if let accounts = plan.accounts, !accounts.isEmpty {
                ForEach(accounts) { account in
                    let title = account.label(using: accountNames, namesKnown: namesKnown)
                    if account.id != accounts.first?.id { Divider().overlay(palette.border) }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: title ?? " ")
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(title == nil ? [] : .isHeader)
                            .accessibilityHidden(title == nil)
                        OCAccountUsageWindows(account: account, title: title, now: now, idPrefix: "usage.plan.\(plan.id)")
                    }
                }
            } else {
                ForEach(plan.windows) { OCUsageBar(window: $0, now: now) }
                if let note = plan.note {
                    if !plan.windows.isEmpty { Divider().overlay(palette.border) }
                    Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .duetCard(cornerRadius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage.plan." + plan.id)
    }
}

/// One flat plan: its name, and what this server counted from OpenCode's steps.
struct OCFlatPlanUsageCard: View {
    let balance: OCProviderBalance
    var fresh = true
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    title
                    Spacer(minLength: 0)
                    limit
                }
                VStack(alignment: .leading, spacing: 2) {
                    title
                    limit
                }
            }
            if let wallet = balance.planBalanceText() {
                Divider().overlay(palette.border)
                row(String(localized: "Pay-as-you-go balance"), wallet)
            }
            if let usage = balance.usage, usage.today != nil || (fresh && usage.live != nil) {
                Divider().overlay(palette.border)
                if fresh, let live = usage.live {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: String(localized: "Agents"))
                            .font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                        row(String(localized: "Answering now"), live.answeringText())
                        row(String(localized: "Waiting"), live.waitingText())
                        row(String(localized: "Peak today"), live.peakText())
                        if let since = live.peakSinceText(timeZone: usage.timeZone) {
                            Text("Counting since \(since).")
                                .font(.footnote).foregroundStyle(palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let today = usage.today, let week = usage.last7Days {
                    if fresh && usage.live != nil { Divider().overlay(palette.border) }
                    VStack(alignment: .leading, spacing: 12) {
                        period(String(localized: "Today"), today)
                        period(String(localized: "Last 7 days"), week)
                    }
                }
                if let wait = usage.wait {
                    Divider().overlay(palette.border)
                    VStack(alignment: .leading, spacing: 3) {
                        row(String(localized: "Wait before an answer starts"), wait.waitText())
                        Text("Average over the last \(wait.minutes) minutes.")
                            .font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                Text("Counted on this server; use of the same key elsewhere isn’t included.")
                    .font(.footnote).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .duetCard(cornerRadius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage.plan." + balance.id)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: balance.name).font(.headline).accessibilityAddTraits(.isHeader)
            if let plan = balance.planSubtitle {
                Text(verbatim: plan).font(.footnote).foregroundStyle(palette.muted)
            }
        }
    }

    private var limit: some View {
        Text(verbatim: balance.note ?? String(localized: "No usage limit"))
            .font(.callout).foregroundStyle(palette.muted)
    }

    private func period(_ title: String, _ totals: OCProviderBalance.Usage.Totals) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
            row(String(localized: "Answers"), totals.answersText())
            row(String(localized: "Tokens"), totals.tokensText())
            if let cost = totals.costText() {
                row(String(localized: "Cost at API prices"), cost)
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: label).font(.callout)
                Spacer(minLength: 0)
                Text(verbatim: value).font(.callout).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: label).font(.callout).foregroundStyle(palette.muted)
                Text(verbatim: value).font(.callout).monospacedDigit()
            }
        }
    }
}

/// Several plans or keys of one provider, with each plan under its name like Claude's accounts.
struct OCProviderPlacement {
    let binding: Binding<Bool>
    let error: String?
    let enabled: Bool
}

/// The worker placement switch lives inside the provider entry, below its plans.
struct OCGroupedPlacementRow: View {
    let placement: OCProviderPlacement
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: placement.binding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: String(localized: "Use the other plan when one is full"))
                        .foregroundStyle(palette.ink)
                    Text(verbatim: String(localized: "New workers only, running ones stay where they are."))
                        .font(.subheadline).foregroundStyle(palette.muted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(OCRowSwitch())
            .disabled(!placement.enabled)
            .accessibilityIdentifier("usage.placeOpenScaleWorkers")
            if let error = placement.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("usage.placeOpenScaleWorkers.error")
            }
        }
    }
}

struct OCProviderUsageGroupCard: View {
    let group: OCUsageLimits.ProviderGroup
    var fresh = true
    var placement: OCProviderPlacement? = nil
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: group.name).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(Array(group.plans.enumerated()), id: \.element.id) { index, plan in
                if index > 0 { Divider().overlay(palette.border) }
                OCGroupedPlanSection(balance: plan, fresh: fresh)
            }
            if let placement {
                Divider().overlay(palette.border)
                OCGroupedPlacementRow(placement: placement)
            }
            if !group.credits.isEmpty {
                Divider().overlay(palette.border)
                ForEach(group.credits) { credit in
                    OCCreditSummaryRow(balance: credit)
                }
            }
            if group.plans.contains(where: { $0.usage != nil }) {
                Text("Counted on this server; use of the same key elsewhere isn’t included.")
                    .font(.footnote).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .duetCard(cornerRadius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage.group." + group.id)
    }
}

struct OCGroupedPlanSection: View {
    let balance: OCProviderBalance
    var fresh = true
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    title
                    Spacer(minLength: 0)
                    limit
                }
                VStack(alignment: .leading, spacing: 2) {
                    title
                    limit
                }
            }
            if let wallet = balance.planBalanceText() {
                row(String(localized: "Pay-as-you-go balance"), wallet)
            }
            if let usage = balance.usage {
                if fresh, let live = usage.live {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 18) {
                            liveValue(String(localized: "Answering now"), live.answeringText())
                            liveValue(String(localized: "Waiting"), live.waitingText())
                            liveValue(String(localized: "Peak today"), live.peakText())
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            row(String(localized: "Answering now"), live.answeringText())
                            row(String(localized: "Waiting"), live.waitingText())
                            row(String(localized: "Peak today"), live.peakText())
                        }
                    }
                    if let since = live.peakSinceText(timeZone: usage.timeZone) {
                        Text("Counting since \(since).")
                            .font(.footnote).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let today = usage.today, let week = usage.last7Days {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .top, spacing: 24) {
                            period(String(localized: "Today"), today)
                            period(String(localized: "Last 7 days"), week)
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            period(String(localized: "Today"), today)
                            period(String(localized: "Last 7 days"), week)
                        }
                    }
                }
                if let wait = usage.wait {
                    VStack(alignment: .leading, spacing: 2) {
                        row(String(localized: "Wait before an answer starts"), wait.waitText())
                        Text("Average over the last \(wait.minutes) minutes.")
                            .font(.footnote).foregroundStyle(palette.muted)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage.plan." + balance.id)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: balance.name).font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let plan = balance.planSubtitle {
                Text(verbatim: plan).font(.footnote).foregroundStyle(palette.muted)
            }
        }
    }

    private var limit: some View {
        Text(verbatim: balance.note ?? String(localized: "No usage limit"))
            .font(.footnote).foregroundStyle(palette.muted)
    }

    private func liveValue(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: label).font(.footnote).foregroundStyle(palette.muted)
            Text(verbatim: value).font(.callout).monospacedDigit()
        }
    }

    private func period(_ title: String, _ totals: OCProviderBalance.Usage.Totals) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
            row(String(localized: "Answers"), totals.answersText())
            row(String(localized: "Tokens"), totals.tokensText())
            if let cost = totals.costText() {
                row(String(localized: "Cost at API prices"), cost)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ label: String, _ value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: label).font(.callout)
                Spacer(minLength: 0)
                Text(verbatim: value).font(.callout).monospacedDigit()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: label).font(.callout).foregroundStyle(palette.muted)
                Text(verbatim: value).font(.callout).monospacedDigit()
            }
        }
    }
}

struct OCCreditSummaryRow: View {
    let balance: OCProviderBalance
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: balance.name).font(.callout)
            Spacer(minLength: 0)
            if let amount = balance.balanceText() {
                Text(verbatim: amount).font(.callout).monospacedDigit()
            } else if let note = balance.displayNote {
                Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("usage.balance." + balance.id)
    }
}

/// One API-key provider: its credit balance, or a note and billing link.
struct OCProviderBalanceRow: View {
    let balance: OCProviderBalance
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .callout) private var titleSize: CGFloat = 16
    @ScaledMetric(relativeTo: .callout) private var valueSize: CGFloat = 16
    @ScaledMetric(relativeTo: .subheadline) private var noteSize: CGFloat = 14
    @ScaledMetric(relativeTo: .caption) private var arrowSize: CGFloat = 12

    @ViewBuilder var body: some View {
        if balance.showsBillingLink {
            content.accessibilityElement(children: .contain)
        } else {
            content.accessibilityElement(children: .combine)
        }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: balance.name)
                    .font(.system(size: titleSize))
                    .foregroundStyle(palette.ink)
                if let note = balance.displayNote {
                    Text(verbatim: note)
                        .font(.system(size: noteSize))
                        .foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
        .frame(minHeight: 50)
        .accessibilityIdentifier("usage.balance." + balance.id)
    }

    @ViewBuilder private var trailing: some View {
        if let plan = balance.planText {
            value(plan, tone: balance.tone)
        } else if let amount = balance.balanceText() {
            value(amount, tone: balance.tone)
        } else if balance.showsBillingLink, let url = balance.billingURL {
            Link(destination: url) {
                HStack(spacing: 2) {
                    Text(verbatim: String(localized: "Billing"))
                    Text(verbatim: "↗").font(.system(size: arrowSize)).accessibilityHidden(true)
                }
                .font(.system(size: noteSize))
                .foregroundStyle(palette.accentInk)
                .padding(.top, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: String(localized: "Billing")))
        }
    }

    private func value(_ text: String, tone: OCProviderBalance.Tone) -> some View {
        Text(verbatim: text)
            .font(.system(size: valueSize, weight: tone == .low || tone == .reached ? .medium : .regular))
            .monospacedDigit()
            .foregroundStyle(color(tone))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.top, 1)
    }

    private func color(_ tone: OCProviderBalance.Tone) -> Color {
        switch tone {
        case .normal: palette.ink
        case .low: palette.warn
        case .reached: OCUsageBar.reachedColor(scheme)
        case .muted: palette.muted
        }
    }
}

struct OCAccountUsageWindows: View {
    let account: OCPlanUsage.Account
    let title: String?
    let now: Date
    let idPrefix: String
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let windows = account.displayWindows(now: now)
        if windows.isEmpty {
            Text(account.isStale(now: now) ? "Usage reading is out of date" : "Usage unavailable")
                .font(.callout).foregroundStyle(palette.muted)
        } else {
            ForEach(windows) { window in
                OCUsageBar(window: window, accountTitle: title, now: now)
                    .accessibilityIdentifier("\(idPrefix).\(account.id).\(window.id)")
            }
        }
    }
}

struct OCUsageBar: View {
    let window: OCPlanUsage.Window
    var accountTitle: String? = nil
    var now: Date = .now
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    static func reachedColor(_ scheme: ColorScheme) -> Color { Color(duetHex: scheme == .dark ? 0xFF8A7A : 0xA3281C) }

    private var color: Color {
        switch window.level {
        case .normal: palette.ink
        case .near: palette.warn
        case .reached: Self.reachedColor(scheme)
        }
    }

    var body: some View {
        let reset = window.reset(now: now)
        let pace = window.paceLine(now: now)
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) { name; Spacer(minLength: 0); amount }
                VStack(alignment: .leading, spacing: 2) { name; amount }
            }
            Capsule().fill(palette.hover)
                .overlay(alignment: .leading) {
                    GeometryReader { space in
                        Capsule().fill(color).frame(width: space.size.width * min(1, (window.reached ? 100 : window.percent ?? 0) / 100))
                    }
                }
                .clipShape(Capsule())
                .frame(height: 6)
            if let reset {
                Text(verbatim: reset).font(.footnote).foregroundStyle(palette.muted)
            }
            if let pace {
                paceText(pace).font(.footnote).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleName)
        .accessibilityValue([window.amount, reset, pace?.text].compactMap { $0 }.joined(separator: ", "))
    }

    private func paceText(_ line: OCPlanUsage.PaceLine) -> Text {
        guard let early = line.early else { return Text(verbatim: line.rest).foregroundStyle(palette.muted) }
        let amber = palette.warn.mix(with: palette.muted, by: 0.32, in: .device)
        let warning = Text(verbatim: early).foregroundStyle(amber)
        let explanation = Text(verbatim: line.rest).foregroundStyle(palette.muted)
        return Text("\(warning) \(explanation)")
    }

    private var windowName: String { window.label ?? String(localized: "Allowance") }
    private var accessibleName: String {
        guard let accountTitle else { return windowName }
        return String(localized: "\(accountTitle), \(windowName)")
    }
    private var name: some View { Text(verbatim: windowName).font(.callout) }
    private var amount: some View {
        Text(verbatim: window.amount).font(.callout.weight(window.level == .normal ? .regular : .semibold))
            .monospacedDigit().foregroundStyle(color)
    }
}

/// The same choice appears with plans and limits, or with the models when a server has no limits to show.
struct OCPlanLimitMenu: View {
    @Binding var choice: OCPlanLimit
    @State private var confirmingCredits = false

    var body: some View {
        Menu {
            ForEach(OCPlanLimit.allCases) { option in
                Button {
                    guard option != choice else { return }
                    if option == .keepGoing { confirmingCredits = true }
                    else { choice = option }
                } label: {
                    if option == choice { Label(option.title, systemImage: "checkmark") }
                    else { Text(verbatim: option.title) }
                }
            }
        } label: {
            OCSettingsLine(title: String(localized: "When a plan runs out"), value: choice.title, indicator: "chevron.up.chevron.down")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("When a plan runs out")
        .accessibilityValue(choice.title)
        .accessibilityIdentifier("models.fallback.planLimit")
        .confirmationDialog("Use paid credits when the plan runs out?", isPresented: $confirmingCredits, titleVisibility: .visible) {
            Button("Keep going") {
                if choice != .keepGoing { choice = .keepGoing }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: OCPlanLimit.keepGoing.note)
        }
    }
}

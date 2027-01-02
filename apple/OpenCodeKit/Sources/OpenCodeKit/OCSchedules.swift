import SwiftUI

/// A timer belongs to OpenCode. This view never schedules work on the device.
struct OCScheduleItem: Identifiable, Equatable, Sendable {
    static let path = "/api/experimental/automation"

    let id: String
    let sessionID: String?
    let name: String
    let status: String
    let detail: String
    let trigger: String
    let next: Date?
    let raw: OCValue

    init(_ row: OCValue, sessionID: String? = nil) throws {
        let owner = row["sessionID"].string
        guard let id = row["id"].string, id.hasPrefix("aut_"),
              row["sessionID"] == .null || owner != nil,
              sessionID == nil || owner == sessionID,
              let name = row["name"].string, let status = row["status"].string else {
            throw OCError("OpenCode returned an unexpected schedule for this conversation.")
        }
        self.id = id
        self.sessionID = owner
        self.name = name
        self.status = status
        raw = row
        let action = row["action"]
        switch action["type"].string {
        case "prompt": detail = action["prompt"].string ?? "Scheduled prompt"
        case "shell": detail = "Shell command"
        case "code": detail = "Code Mode"
        default: detail = "Scheduled action"
        }
        let when = row["trigger"]
        switch when["type"].string {
        case "at": trigger = "Once"
        case "every":
            let value = when["every"].string ?? "interval"
            trigger = OCScheduleTiming(every: value)?.summary ?? "Every " + value
        case "cron":
            let line = OCScheduleTiming(cron: when["cron"].string ?? "").summary
            let zone = (when["tz"].string ?? row["tz"].string).flatMap(TimeZone.init(identifier:))
            // The time zone matters only where it differs from the reader's own.
            trigger = zone.map { $0.secondsFromGMT() == TimeZone.current.secondsFromGMT() ? line : line + ", " + Self.city($0) } ?? line
        case "event": trigger = [when["server"].string, when["event"].string].compactMap { $0 }.joined(separator:" · ")
        default: trigger = "OpenCode schedule"
        }
        next = row["nextDueAt"].int.map { Date(timeIntervalSince1970:Double($0) / 1000) }
    }

    var timeZone: TimeZone? {
        (raw["trigger"]["tz"].string ?? raw["tz"].string).flatMap(TimeZone.init(identifier:))
    }
    var sendsPrompt: Bool { raw["action"]["type"].string == "prompt" }
    var hasTimer: Bool { ["at", "every", "cron"].contains(raw["trigger"]["type"].string ?? "") }

    fileprivate func sameDefinition(as other: Self) -> Bool {
        name == other.name && timeZone == other.timeZone
            && raw["trigger"] == other.raw["trigger"] && raw["action"] == other.raw["action"]
    }

    func afterStatusChange(_ action: OCScheduleAction, from row: Self, to updated: Self) -> Self? {
        guard (action == .pause && row.status == "active" && updated.status == "paused")
                || (action == .resume && row.status == "paused" && updated.status == "active") else { return nil }
        guard id == row.id, id == updated.id, sessionID == row.sessionID, sessionID == updated.sessionID,
              status == row.status, sameDefinition(as: row), sameDefinition(as: updated) else { return nil }
        var result = raw
        result["status"] = .string(updated.status)
        return try? Self(result, sessionID: sessionID)
    }

    var running: Bool { raw["running"].bool == true || (raw["running"].int ?? 0) > 0 || !raw["running"].array.isEmpty }
    var last: Date? { raw["lastRunAt"].int.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    var lastFailed: Bool {
        let outcome = raw["lastOutcome"]
        return ["error", "failed", "failure", "timeout"]
            .contains((outcome.string ?? outcome["type"].string ?? outcome["status"].string ?? "").lowercased())
    }

    /// When it runs next and how the last run went, in plain words.
    var activity: String { activity(showNext: true) }

    func activity(showNext: Bool) -> String {
        var lines: [String] = []
        if running { lines.append("Running now.") }
        else if showNext, status == "active", let next { lines.append("Next " + Self.moment(next) + ".") }
        if let last {
            // For a prompt, OpenCode reports only that it was sent, not how the work went.
            let start = switch raw["lastOutcome"].string {
            case _ where lastFailed: "The last run failed, "
            case "skipped": "The last run was skipped, "
            default: sendsPrompt ? "Last sent " : "Last ran "
            }
            lines.append(start + Self.moment(last) + ".")
        }
        else if !running { lines.append(status == "done" ? "It never ran." : "Has not run yet.") }
        return lines.joined(separator: " ")
    }

    static func moment(_ date: Date, in zone: TimeZone? = nil) -> String {
        let format = DateFormatter()
        format.dateStyle = .medium
        format.timeStyle = .short
        if let zone { format.timeZone = zone }
        format.doesRelativeDateFormatting = true
        format.formattingContext = .middleOfSentence
        return format.string(from: date)
    }

    static func city(_ zone: TimeZone) -> String {
        zone.identifier.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? zone.identifier
    }

    static func list(_ response: OCValue, sessionID: String? = nil) throws -> [Self] {
        guard case .array(let rows) = response["data"] else { throw OCError("Couldn’t read the schedule list.") }
        let items = try rows.map { try Self($0,sessionID:sessionID) }
        guard Set(items.map(\.id)).count == items.count else { throw OCError("OpenCode repeated a schedule.") }
        return items
    }

    static func read(_ api: OCAPI, sessionID: String? = nil) async throws -> [Self] {
        let query = sessionID.map { ["sessionID": $0] } ?? [:]
        let response = try await api.inventory(path, query: query, waiting: sessionID != nil)
        guard response.complete else { throw OCError("OpenCode returned an incomplete schedule list.") }
        return try list(response.data, sessionID: sessionID)
    }
}

struct OCScheduleDraft: Equatable {
    enum Frequency: String, CaseIterable {
        case once = "Once", daily = "Every day", weekdays = "Weekdays", weekly = "Weekly", interval = "At intervals"
        case cron = "Custom"
    }
    var name = ""
    var prompt = ""
    var frequency = Frequency.weekdays
    var date = Date.now.addingTimeInterval(3600)
    var hour = 9
    var minute = 0
    var days: Set<Int> = [1]
    var count = 2
    var unit = OCScheduleTiming.Unit.hour
    var cron = "0 9 * * 1-5"
    var timeZone = TimeZone.current.identifier
    var displayTimeZone: TimeZone { TimeZone(identifier: timeZone) ?? .current }
    // Kept when a one-time schedule has no stored time so an untouched placeholder does not look edited.
    private var fallbackDate: Date?

    init() {}

    /// Fills the editor from a schedule OpenCode already has.
    init(_ item: OCScheduleItem, now: Date = .now) {
        name = item.name
        prompt = item.raw["action"]["prompt"].string ?? ""
        if let zone = item.timeZone { timeZone = zone.identifier }
        let trigger = item.raw["trigger"]
        switch trigger["type"].string {
        case "at":
            frequency = .once
            if let stored = Self.scheduledDate(for: item) {
                date = stored
            } else {
                let fallback = now.addingTimeInterval(3600)
                date = fallback
                fallbackDate = fallback
            }
        case "every":
            if case .every(let count, let unit)? = OCScheduleTiming(every: trigger["every"].string ?? "") {
                (frequency, self.count, self.unit) = (.interval, count, unit)
            } else {
                // An interval the editor can't show stays as it is until the owner picks another timing.
                (frequency, cron) = (.cron, "")
            }
        default:
            let line = trigger["cron"].string ?? ""
            cron = line
            frequency = .cron
            if case .days(let days, let hour, let minute) = OCScheduleTiming(cron: line) {
                (self.hour, self.minute, self.days) = (hour, minute, days)
                frequency = days == OCScheduleTiming.everyDay ? .daily : days == OCScheduleTiming.weekdays ? .weekdays : .weekly
            }
        }
    }

    var ready: Bool {
        ![name, prompt].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Nil when the schedule runs once.
    var timing: OCScheduleTiming? {
        switch frequency {
        case .once: nil
        case .daily: .days(OCScheduleTiming.everyDay, hour: hour, minute: minute)
        case .weekdays: .days(OCScheduleTiming.weekdays, hour: hour, minute: minute)
        case .weekly: .days(days, hour: hour, minute: minute)
        case .interval: .every(count, unit)
        case .cron: .cron(cron.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func trigger(now: Date = .now) throws -> OCValue {
        guard TimeZone(identifier: timeZone) != nil else { throw OCError("Choose a time zone.") }
        var trigger: OCValue = ["tz":.string(timeZone)]
        guard let timing else {
            guard date > now else { throw OCError("Choose a time in the future.") }
            trigger["type"] = "at"
            trigger["at"] = .string(date.ISO8601Format())
            return trigger
        }
        switch timing {
        case .every(let count, _):
            guard count > 0 else { throw OCError("Choose how often it runs.") }
            trigger["type"] = "every"
            trigger["every"] = .string(timing.stored)
        case .days(let days, _, _):
            guard !days.isEmpty else { throw OCError("Choose at least one day.") }
            trigger["type"] = "cron"
            trigger["cron"] = .string(timing.stored)
        case .cron(let line):
            guard !line.isEmpty else { throw OCError("Enter a cron expression.") }
            trigger["type"] = "cron"
            trigger["cron"] = .string(line)
        }
        return trigger
    }

    func payload(sessionID: String, now: Date = .now) throws -> OCValue {
        let title = name.trimmingCharacters(in:.whitespacesAndNewlines)
        let message = prompt.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !title.isEmpty, !message.isEmpty, !sessionID.isEmpty else {
            throw OCError("Enter a name and prompt for this conversation.")
        }
        return ["sessionID":.string(sessionID),"name":.string(title),"trigger":try trigger(now:now),
                "action":["type":"prompt","prompt":.string(message),"to":["session":.string(sessionID)]]]
    }

    private static func scheduledDate(for item: OCScheduleItem) -> Date? {
        item.next ?? scheduledDate(item.raw["trigger"]["at"])
    }

    private static func scheduledDate(_ at: OCValue) -> Date? {
        if let ms = at.int { return Date(timeIntervalSince1970: Double(ms) / 1000) }
        guard let text = at.string else { return nil }
        return (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }

    func dateChanged(from before: Self) -> Bool {
        if let fallback = fallbackDate, before.fallbackDate != nil { return date != fallback }
        return date != before.date
    }

    func differs(from before: Self) -> Bool {
        name != before.name || prompt != before.prompt || timing != before.timing
            || timeZone != before.timeZone || (frequency == .once && dateChanged(from: before))
    }

    func summary(comparedTo original: Self?) -> String {
        guard let timing else {
            let zone = displayTimeZone
            return "Runs once, \(OCScheduleItem.moment(date, in: zone)), \(OCScheduleItem.city(zone))."
        }
        let kept = original.map { timing == $0.timing && timeZone == $0.timeZone } ?? false
        switch timing {
        case .every(let count, let unit):
            let length = count == 1 ? unit.rawValue : "\(count) \(unit.title(count))"
            // An unchanged timer keeps running as it was.
            return kept ? "Runs every \(length)." : "Runs every \(length) from when you save."
        case .days(let days, _, _) where days.isEmpty: return "Choose at least one day."
        case .days: return "Runs: " + timing.summary + "."
        case .cron(let line):
            if case .days = OCScheduleTiming(cron: line) { return "Runs: " + OCScheduleTiming(cron: line).summary + "." }
            guard line.isEmpty else { return "Uses the cron expression under Advanced." }
            return kept ? "Keeps its current timing." : "Enter a cron expression."
        }
    }

    /// Only what the owner changed. A new trigger restarts the timer, so an unchanged one stays out.
    func changes(from item: OCScheduleItem, onto newer: OCScheduleItem? = nil,
                 submitted: Self? = nil, now: Date = .now) throws -> OCValue {
        let before = submitted ?? Self(item, now: now)
        var body: OCValue = [:]
        let title = name.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !title.isEmpty else { throw OCError("Enter a name.") }
        if title != item.name { body["name"] = .string(title) }
        if item.sendsPrompt {
            let message = prompt.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !message.isEmpty else { throw OCError("Enter a prompt.") }
            if message != before.prompt.trimmingCharacters(in:.whitespacesAndNewlines) {
                let current = newer ?? item
                guard current.sendsPrompt else { throw OCError("This schedule no longer sends a prompt.") }
                var action = current.raw["action"]
                action["prompt"] = .string(message)
                body["action"] = action
            }
        }
        let moved = frequency == .once && before.frequency == .once ? dateChanged(from: before) : timing != before.timing
        let rezoned = timeZone != before.timeZone
        if item.hasTimer, moved || rezoned {
            if let newer {
                body["trigger"] = try trigger(on: newer, from: before.timing, moved: moved, rezoned: rezoned, now: now)
            } else {
                body["trigger"] = try trigger(now: now)
            }
        }
        return body
    }

    private func trigger(on item: OCScheduleItem, from original: OCScheduleTiming?,
                         moved: Bool, rezoned: Bool, now: Date) throws -> OCValue {
        guard item.hasTimer || moved else { throw OCError("This schedule no longer runs on a timer.") }
        let current = item.raw["trigger"]
        var replacement = moved ? try trigger(now: now) : current
        if moved, case .days(let oldDays, let oldHour, let oldMinute)? = original,
           case .days(let days, let hour, let minute)? = timing {
            let line = current["cron"].string ?? ""
            let latest = OCScheduleTiming(cron: line)
            guard current["type"].string == "cron", case .days(let newDays, let newHour, let newMinute) = latest else {
                throw OCError("This schedule changed somewhere else. Check it before trying again.")
            }
            let merged = OCScheduleTiming.days(days == oldDays ? newDays : days,
                                               hour: hour == oldHour ? newHour : hour,
                                               minute: minute == oldMinute ? newMinute : minute)
            if merged == latest, !rezoned { return current }
            replacement["cron"] = .string(merged == latest ? line : merged.stored)
        }
        var fields = replacement["type"] == current["type"]
            ? current.object.merging(replacement.object) { _, new in new } : replacement.object
        if rezoned {
            guard TimeZone(identifier: timeZone) != nil else { throw OCError("Choose a time zone.") }
            fields["tz"] = .string(timeZone)
        } else {
            fields["tz"] = (current["tz"].string ?? item.raw["tz"].string).map { .string($0) }
        }
        return .object(fields)
    }

    static func matchesCreate(_ body: OCValue, in item: OCScheduleItem) -> Bool {
        guard item.raw["sessionID"] == body["sessionID"], item.raw["action"] == body["action"], item.raw["expires"] == .null,
              applied(body, to: item) else { return false }
        if body["trigger"]["type"].string == "at" {
            guard let sent = scheduledDate(body["trigger"]["at"]) else { return false }
            return scheduledDate(item.raw["trigger"]["at"]) == sent
        }
        return true
    }

    /// Whether `item` already has every change in `body`. The server can write a timing its own way.
    static func applied(_ body: OCValue, to item: OCScheduleItem) -> Bool {
        if let title = body["name"].string, title != item.name { return false }
        if let message = body["action"]["prompt"].string, !item.sendsPrompt || message != item.raw["action"]["prompt"].string {
            return false
        }
        let wanted = body["trigger"]
        guard wanted != .null else { return true }
        let current = item.raw["trigger"]
        guard wanted["type"] == current["type"] else { return false }
        if let zone = wanted["tz"].string, TimeZone(identifier: zone) != item.timeZone { return false }
        switch wanted["type"].string {
        case "at":
            // The time is sent in whole seconds.
            guard let date = scheduledDate(wanted["at"]), let stored = scheduledDate(current["at"]) ?? item.next else {
                return false
            }
            return abs(date.timeIntervalSince(stored)) < 1
        case "every":
            if wanted["every"] == current["every"] { return true }
            guard let every = OCScheduleTiming(every: wanted["every"].string ?? "") else { return false }
            return every == OCScheduleTiming(every: current["every"].string ?? "")
        case "cron":
            guard let cron = wanted["cron"].string, let stored = current["cron"].string else { return false }
            return OCScheduleTiming(cron: cron.trimmingCharacters(in: .whitespacesAndNewlines))
                == OCScheduleTiming(cron: stored.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return wanted == current
        }
    }
}

struct OCSchedules: View {
    let api: OCAPI
    let session: OCSession
    var changed: () -> Void = {}

    var body: some View {
        OCScheduleList(api: api, session: session, changed: changed)
            .id(Scope(server: api.scopeID, session: session.id))
    }

    static func canRefreshEditor(hasUnsaved: Bool, saveProblem: OCScheduleSave.Problem?) -> Bool {
        // Saving compares the draft with the item it was edited from.
        !hasUnsaved && saveProblem == nil
    }

    /// The side-by-side layout waits while a brief or schedule editor is open,
    /// so resizing doesn't pop a pushed brief or turn an open editor into a sheet.
    static func wideLayout(fits: Bool, current: Bool, detailOpen: Bool) -> Bool {
        detailOpen ? current : fits
    }

    enum DetailPlacement: Equatable {
        case beside, over
    }

    static func fitsWide(_ width: CGFloat) -> Bool { width >= 820 }

    static func detailPlacement(fitsWide: Bool) -> DetailPlacement {
        fitsWide ? .beside : .over
    }

    private struct Scope: Hashable {
        let server: UUID
        let session: String
    }
}

private struct OCScheduleList: View {
    let api: OCAPI
    let session: OCSession
    let changed: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var items: [OCScheduleItem]?
    @State private var notice: String?
    @State private var editing: Editing?
    @State private var briefing = false
    @State private var briefPaused: Bool?
    @State private var wide = false
    @State private var fitsWide = false
    @State private var reading = false
    @State private var writing = false
    @State private var saveProblem: OCScheduleSave.Problem?
    @State private var quietPage = OCQuietPage()
    @State private var resumed: OCScheduleResumeMark?
    @State private var readID = UUID()
    /// A write with its own reload may already have read the catalog revision.
    @State private var lastRead: OCCatalogRead<String>?
    @State private var editScope = OCOpenEdit.Scope()
    /// Holds the in-progress draft without redrawing the schedule list on every keystroke.
    private final class DraftBox {
        var value: OCScheduleDraft?
    }

    @State private var candidate: OCScheduleItem?
    @State private var unsavedDraft = DraftBox()
    @State private var hasUnsaved = false
    @State private var leaving: Leaving?
    @State private var discarding = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @Environment(OCOpenEdit.self) private var openEdit: OCOpenEdit?

    /// Where the person was going when the open editor had changes.
    private enum Leaving { case edit(OCScheduleItem?), brief, back }

    private struct Editing: Identifiable {
        let item: OCScheduleItem?
        var statusBaseline: OCScheduleItem?
        var id: String { item?.id ?? "new" }
    }

    private let path = OCScheduleItem.path

    private var canRefreshEditor: Bool {
        OCSchedules.canRefreshEditor(hasUnsaved: hasUnsaved, saveProblem: saveProblem)
    }

    private var detailOpen: Bool { briefing || editing != nil }

    private func readTrigger(writing: Bool) -> OCCatalogRead<String>? {
        OCCatalogChanges.scheduleRead(in: session.directory ?? "", catalogs: catalogs,
                                      active: phase == .active, writing: writing)
    }

    var body: some View {
        let read = readTrigger(writing: writing)
        return layout
            .background(palette.background)
            .navigationTitle("Schedules")
            .ocProjectDoneToolbar(disabled: writing || hasUnsaved)
            // The system's Back would close an open editor without asking.
            .navigationBarBackButtonHidden(wide && (hasUnsaved || writing) && isPresented)
            .toolbar {
                if wide, hasUnsaved, isPresented {
                    ToolbarItem(placement: .navigation) {
                        Button("Back", systemImage: "chevron.backward") { ask(.back) }
                            .accessibilityIdentifier("schedules.back")
                    }
                }
            }
            .interactiveDismissDisabled(wide && (hasUnsaved || writing))
            .onChange(of: hasUnsaved, initial: true) { _, _ in syncEdit() }
            .onChange(of: writing) { _, _ in syncEdit() }
            .onAppear { syncEdit() }
            .onDisappear {
                editScope.remove()
                lastRead = nil
            }
            #if os(iOS)
            .toolbar {
                if items?.isEmpty == false {
                    ToolbarItem(placement: .primaryAction) { newSchedule }
                }
            }
            #endif
            .disabled(writing)
            .modifier(OCDiscardQuestion(asking: $discarding, discard: discard))
            .ocHoldsLayout(while: detailOpen)
            .onGeometryChange(for: Bool.self) { OCSchedules.fitsWide($0.size.width) } action: { fits in
                fitsWide = fits
                wide = OCSchedules.wideLayout(fits: fits, current: wide, detailOpen: detailOpen)
            }
            .onChange(of: detailOpen) { _, open in
                if !open { wide = OCSchedules.wideLayout(fits: fitsWide, current: wide, detailOpen: false) }
            }
            .onChange(of: phase) { _, phase in if phase != .active { lastRead = nil } }
            .task(id: read) {
                if let read, read != lastRead { await reload() }
            }
            .sheet(item: Binding { wide ? nil : editing } set: { if $0 == nil, !wide { close() } }) {
                editor($0)
                    #if os(macOS)
                    .frame(minWidth: 500, idealWidth: 540, minHeight: 560, idealHeight: 640)
                    #endif
            }
            .navigationDestination(isPresented: Binding { briefing && !wide } set: { if !$0, !wide { briefing = false } }) {
                OCProactiveSettings(api: api, session: session).ocTracksSubpage()
            }
            .onChange(of: briefing) { _, open in if !open { Task { await reload() } } }
    }

    /// A wide page edits beside the list. Everywhere else the editor opens over it.
    @ViewBuilder private var layout: some View {
        if wide, let editing {
            widePresentation {
                editor(editing).id(editing.id)
            }
        } else if wide, briefing {
            widePresentation {
                NavigationStack {
                    OCProactiveSettings(api: api, session: session, done: { briefing = false })
                }
            }
        } else { list }
    }

    /// Keep the same wide detail mounted, but place it over the list when the
    /// window is too narrow to give both room. The covered list stops taking
    /// hits and drops out of the accessibility tree until the window widens.
    @ViewBuilder private func widePresentation<Detail: View>(@ViewBuilder detail: () -> Detail) -> some View {
        let alongside = OCSchedules.detailPlacement(fitsWide: fitsWide) == .beside
        let layout = alongside ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(ZStackLayout())
        layout {
            list
                .frame(minWidth: alongside ? 390 : 0, maxWidth: alongside ? 390 : .infinity,
                       maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(alongside)
                .accessibilityHidden(!alongside)
                .disabled(!alongside)
            detail()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.background)
                .overlay(alignment: .leading) {
                    if alongside { Rectangle().fill(palette.border).frame(width: 1).accessibilityHidden(true) }
                }
        }
    }

    private func edit(_ item: OCScheduleItem?) {
        let target = Editing(item: item)
        if wide, editing?.id == target.id {
            if canRefreshEditor, editing?.item != item { editing = target }
            return
        }
        guard !wide || !hasUnsaved else { return ask(.edit(item)) }
        show(target)
    }

    private func openBrief() {
        guard !wide || !hasUnsaved else { return ask(.brief) }
        close()
        briefing = true
    }

    private func ask(_ next: Leaving) {
        leaving = next
        discarding = true
    }

    private func discard() {
        guard let leaving else { return }
        setUnsaved(nil)
        switch leaving {
        case .edit(let item): show(.init(item: item))
        case .brief: openBrief()
        case .back: dismiss()
        }
    }

    private func show(_ target: Editing) {
        briefing = false
        setUnsaved(nil)
        saveProblem = nil
        editing = target
    }

    private func close() {
        editing = nil
        setUnsaved(nil)
        saveProblem = nil
    }

    private func setUnsaved(_ draft: OCScheduleDraft?) {
        unsavedDraft.value = draft
        let dirty = draft != nil
        if hasUnsaved != dirty { hasUnsaved = dirty }
    }

    private func syncEdit() {
        editScope.update(in: openEdit, changed: hasUnsaved, saving: writing, discard: close)
    }

    private func editor(_ target: Editing) -> some View {
        OCScheduleEditor(api: api, session: session, item: target.item, statusBaseline: target.statusBaseline,
                         unsaved: Binding(get: { unsavedDraft.value }, set: { setUnsaved($0) }),
                         writing: $writing, problem: $saveProblem, resumed: {
            changed()
            if editing?.id == target.id { close() }
            await reload(resuming: $0)
        }) {
            close()
        } finish: { outcome in
            changed()
            if editing?.id == target.id { close() }
            await reload()
            if let outcome { notice = outcome }
        }
    }

    private var newSchedule: some View {
        Button("New schedule", systemImage: "plus") { edit(nil) }
            .accessibilityIdentifier("schedules.new")
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:14) {
                if let notice {
                    Label(notice,systemImage:"exclamationmark.triangle").foregroundStyle(palette.warn)
                }
                if let items {
                    if items.isEmpty {
                        ContentUnavailableView {
                            Label("No schedules yet",systemImage:"calendar.badge.clock")
                        } description: {
                            Text("Send a prompt to this conversation later, or again and again.")
                        } actions: {
                            Button { edit(nil) } label: {
                                Label("New schedule",systemImage:"plus").frame(minHeight:30)
                            }
                            .ocProminent()
                            .accessibilityIdentifier("schedules.new")
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        HStack {
                            Text("Messages Unbound sends to \(session.sidebarTitle) for you.")
                                .font(.subheadline).foregroundStyle(palette.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            #if os(macOS)
                            newSchedule
                            #endif
                        }
                        .padding(.horizontal, 4)
                        let managed = items.filter { $0.background == .brief }
                            + items.filter { $0.background == .check }
                            + items.filter { $0.background == .texts }
                        let own = items.filter { $0.background == nil }
                        group(managed, title: nil)
                        group(own.filter { !["paused", "done"].contains($0.status) }, title: managed.isEmpty ? nil : "Yours")
                        group(own.filter { $0.status == "paused" }, title: "Paused")
                        group(own.filter { $0.status == "done" }, title: "Finished")
                    }
                } else if reading { ProgressView("Checking schedules…").frame(maxWidth: .infinity) }
            }
            .padding(16).frame(maxWidth:720).frame(maxWidth:.infinity)
        }
        .refreshable { await reload() }
        .onScrollPhaseChange { _, phase in quietPage.scrolled(phase) }
        .environment(\.ocQuietPage, quietPage)
    }

    @ViewBuilder private func group(_ items: [OCScheduleItem], title: String?) -> some View {
        if !items.isEmpty {
            if let title {
                Text(title).font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                    .padding(.horizontal, 4).padding(.top, 6)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id { Divider().padding(.leading, 47) }
                    if let kind = item.background { managedRow(item, kind) } else { row(item) }
                }
            }
            .duetCard(cornerRadius: 18)
        }
    }

    /// Its settings page changes the timing, so this row has no menu of its own.
    private func managedRow(_ item: OCScheduleItem, _ kind: OCBackground.Kind) -> some View {
        Button(action: openBrief) {
            HStack(spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: kind == .brief ? "sun.max" : kind == .texts ? "message" : "sparkles")
                        .foregroundStyle(palette.muted).ocIconSize().frame(width: 24).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.name).font(.body.weight(.semibold))
                        Text(verbatim: item.trigger).font(.subheadline)
                        Text(verbatim: item.backgroundActivity(paused: briefPaused)).font(.footnote)
                            .foregroundStyle(item.lastFailed || item.skipped != nil && briefPaused != true ? palette.warn : palette.muted)
                    }
                    .foregroundStyle(palette.ink)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.muted).ocIconSize().accessibilityHidden(true)
            }
            .padding(13).contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the brief and check-in settings")
        .accessibilityIdentifier("schedules.background." + kind.rawValue)
    }

    private func row(_ item: OCScheduleItem) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Button { edit(item) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    scheduleIcon(item)
                        .foregroundStyle(palette.muted).ocIconSize().frame(width: 24).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.name).font(.body.weight(.semibold))
                        Text(verbatim: item.trigger).font(.subheadline)
                        Text(verbatim: item.activity).font(.footnote)
                            .foregroundStyle(item.lastFailed ? palette.warn : palette.muted)
                    }
                    .foregroundStyle(palette.ink)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, 13).padding(.vertical, 13)
                .contentShape(Rectangle())
                .accessibilityElement(children: .combine)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edits this schedule")
            .accessibilityIdentifier("schedules.row." + item.id)
            actions(item).padding(.top, 4).padding(.trailing, 4)
        }
    }

    @ViewBuilder private func scheduleIcon(_ item: OCScheduleItem) -> some View {
        let glyph = Image(systemName: item.status == "paused" ? "pause" : item.status == "done" ? "checkmark" : "clock")
        if let resumed, resumed.schedule == item.id, item.status == "active" {
            glyph.ocQuietIcon(resumed.mark, allowed: !reading && !writing && !hasUnsaved) { layer, environment in
                OCScheduleResumeMark.draw(in: layer, tint: palette.muted.resolve(in: environment).cgColor)
            }
        } else { glyph }
    }

    private func actions(_ item: OCScheduleItem) -> some View {
        Menu {
            Button("Edit",systemImage:"pencil") { edit(item) }
            if item.status == "active", item.hasTimer {
                Button("Run now",systemImage:"play") { Task { await change(item,.run) } }
            }
            if ["active","paused"].contains(item.status) {
                Button(item.status == "active" ? "Pause" : "Resume",
                       systemImage:item.status == "active" ? "pause" : "play") {
                    Task { await change(item,item.status == "active" ? .pause : .resume) }
                }
            }
            Divider()
            Button("Delete…",systemImage:"trash",role:.destructive) { candidate = item }
        } label: {
            Image(systemName:"ellipsis").foregroundStyle(palette.muted)
                .ocIconSize().frame(width:44,height:44).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("Actions for \(item.name)")
        .accessibilityIdentifier("schedules.actions." + item.id)
        .confirmationDialog("Delete this schedule?",isPresented:Binding(
            get:{ candidate?.id == item.id },set:{ if !$0 { candidate = nil } }
        ),titleVisibility:.visible) {
            Button("Delete schedule",role:.destructive) { Task { await change(item,.delete) } }
        } message: {
            Text("\(item.name) won’t run again. Messages it already sent stay in the conversation.")
        }
    }

    private func reload(resuming: OCScheduleItem? = nil) async {
        let read = readTrigger(writing: false)
        let ticket = UUID()
        readID = ticket
        reading = true
        defer {
            if ticket == readID {
                reading = false
                if !Task.isCancelled { lastRead = read }
            }
        }
        do {
            let result = try await OCScheduleItem.read(api, sessionID: session.id)
            var paused: Bool? = nil
            if let directory = session.directory, result.contains(where: { $0.background != nil }) {
                paused = (try? await OCProactiveClient(api: api).background(directory: directory))?.settings.paused
            }
            guard ticket == readID, !Task.isCancelled else { return }
            items = result
            if let resuming {
                resumed = result.contains { $0.id == resuming.id && $0.status == "active" }
                    ? OCScheduleResumeMark(schedule: resuming.id, mark: OCQuietMark()) : nil
            }
            briefPaused = paused
            notice = nil
            if let open = editing?.item, canRefreshEditor {
                if let fresh = result.first(where: { $0.id == open.id }) {
                    if fresh != open { editing = Editing(item: fresh) }
                } else {
                    close()
                }
            }
        } catch {
            guard ticket == readID, !Task.isCancelled else { return }
            items = nil
            notice = (error as? OCError)?.status == 403 ? "Schedules are disabled for this conversation." :
                OCServerSelection.explain(error)
        }
    }

    private func change(_ item: OCScheduleItem, _ action: OCScheduleAction) async {
        guard !writing else { return }
        writing = true
        defer { writing = false }
        do {
            let updated = try await action.perform(on: item, api: api, sessionID: session.id)
            updateEditor(after: action, on: item, updated: updated)
            changed()
            await reload(resuming: action.resumed(item, updated))
        } catch {
            changed()
            await reload()
            notice = OCScheduleAction.explain(error)
        }
    }

    private func updateEditor(after action: OCScheduleAction, on row: OCScheduleItem, updated: OCScheduleItem?) {
        guard let open = editing, let item = open.item, item.id == row.id else { return }
        if action == .delete {
            close()
            return
        }
        guard let updated else { return }
        if canRefreshEditor {
            editing = Editing(item: updated)
        } else if let newer = saveProblem?.newer {
            if let baseline = newer.afterStatusChange(action, from: row, to: updated) {
                saveProblem?.newer = baseline
            }
        } else if let baseline = (open.statusBaseline ?? item).afterStatusChange(action, from: row, to: updated) {
            editing = Editing(item: item, statusBaseline: baseline)
        }
    }
}

enum OCScheduleAction: String {
    case run, pause, resume, delete

    func resumed(_ previous: OCScheduleItem, _ returned: OCScheduleItem?) -> OCScheduleItem? {
        guard self == .resume, let returned, previous.id == returned.id,
              OCScheduleResumeMark.matches(previous: previous.status, returned: returned.status,
                                           rendered: returned.status) else { return nil }
        return returned
    }

    /// The schedule must still say what the owner saw when they chose the action.
    @discardableResult
    @MainActor func perform(on item: OCScheduleItem, api: OCAPI, sessionID: String) async throws -> OCScheduleItem? {
        let route = OCScheduleItem.path + "/" + OCAPI.segment(item.id)
        try await Self.confirm(item, api: api, sessionID: sessionID)
        if self == .delete {
            try await api.send("DELETE",route)
            return nil
        }
        let result = try await api.send("POST",route + "/" + rawValue)
        let saved = try OCScheduleItem(result["data"],sessionID:sessionID)
        guard saved.id == item.id, self == .run || saved.status != item.status else {
            throw OCError("Schedule was not updated.")
        }
        return saved
    }

    @MainActor static func confirm(_ item: OCScheduleItem, api: OCAPI, sessionID: String) async throws {
        let response = try await api.get(OCScheduleItem.path + "/" + OCAPI.segment(item.id))
        let fresh = try OCScheduleItem(response["data"],sessionID:sessionID)
        guard fresh.id == item.id else { throw OCError("Unexpected schedule response.") }
        // A run in between changes the times and counts, not what the schedule does.
        guard fresh.sameDefinition(as: item), fresh.status == item.status else {
            throw OCScheduleChanged(current: fresh)
        }
    }

    static func explain(_ error: Error) -> String {
        if error is OCScheduleChanged { return "This schedule changed somewhere else. Check it before trying again." }
        if let failure = error as? OCError, let status = failure.status, (400...499).contains(status) {
            return failure.localizedDescription
        }
        return "Couldn’t confirm the change. Check the schedule before trying again."
    }
}

struct OCScheduleChanged: Error {
    let current: OCScheduleItem
}

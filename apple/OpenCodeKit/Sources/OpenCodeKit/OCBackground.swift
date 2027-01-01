import Foundation
import Observation

/// The morning brief and check-ins. The server's proactive plugin keeps these settings and runs the schedules.
struct OCBackground: Equatable, Sendable {
    enum Kind: String, Sendable { case brief, check, texts }

    struct Settings: Equatable, Sendable {
        var enabled: Bool
        var paused: Bool
        var model: OCModelReference?
        var timeZone: String
        var briefOn: Bool
        /// Times are minutes after midnight in `timeZone`.
        var briefTime: Int
        var checksOn: Bool
        var checkTimes: [Int]
        var quietOn: Bool
        var quietStart: Int
        var quietEnd: Int
        /// Nil where the server doesn't offer these settings.
        var quietAllowQuestions: Bool?
        var quietAllowApprovals: Bool?
        var fallback: Fallback?
        var textsOn: Bool?
        var watchOn: Bool?
    }

    /// The model that takes over. Kept apart from "the server has no such setting".
    enum Fallback: Equatable, Sendable {
        case off, model(OCModelReference)

        var reference: OCModelReference? {
            if case .model(let model) = self { model } else { nil }
        }
    }

    let revision: Int
    let settings: Settings
    let quietAlertsReady: Bool?
    let legacyQuietAlertsDisabled: Bool
    var lastBrief: Date?
    var lastCheck: Date?

    init(_ value: OCValue) throws {
        guard let revision = value["revision"].int, let settings = Settings(value["settings"]) else {
            throw OCError("Couldn’t read the Proactive settings.")
        }
        self.revision = revision
        self.settings = settings
        quietAlertsReady = value["quietAlertsReady"].bool
        legacyQuietAlertsDisabled = value["settings"]["quietAlertsOn"].bool == false
        lastBrief = Self.date(value["lastRun"]["brief"])
        lastCheck = Self.date(value["lastRun"]["check"])
    }

    private static func date(_ value: OCValue) -> Date? {
        value.int.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    /// Why the server skipped a run or won't use a model. Reasons it uses for ordinary quiet aren't problems.
    static func problem(_ reason: String) -> String? {
        switch reason.split(separator: ":").first {
        case "plan_limit": String(localized: "Your plan is almost used up.")
        case "model_not_on_plan": String(localized: "Your ChatGPT plan doesn’t include this model.")
        case "plan_usage_unknown": String(localized: "Your ChatGPT plan’s usage couldn’t be checked.")
        case "model_pay_per_use": String(localized: "This model is billed for each use, so background work doesn’t use it.")
        case "model_not_loaded": String(localized: "This model isn’t loaded on your computer.")
        case "everything_conversation_changed": String(localized: "Everything has moved to a new conversation.")
        default: nil
        }
    }

    static func explain(_ failure: String) -> String {
        let parts = failure.split(separator: ":", maxSplits: 1).map(String.init)
        switch parts.first {
        case "settings_conflict":
            return String(localized: "These settings changed on another device. Check them, then make your change again.")
        case "choose_a_background_model": return String(localized: "Choose a model first.")
        case "choose_a_local_model":
            return String(localized: "New texts need a newer Proactive on this server. Update it under Connections, then try again.")
        case "check_times_need_same_minute":
            return String(localized: "All check-ins need to run at the same minute of the hour.")
        case "resume_in_scheduled_first":
            return String(localized: "\(parts.count > 1 ? parts[1] : "A schedule") is paused. Resume it, then change its time.")
        case "everything_conversation_unavailable":
            return String(localized: "Couldn’t find the Everything conversation on the server.")
        case "quiet_alerts_wake_unavailable":
            return String(localized: "Quiet hours need an OpenCode catch-up schedule. Make sure automations are enabled, then try again.")
        case "quiet_alerts_off_other_changes_unsaved":
            return String(localized: "Quiet hours are off. OpenCode couldn’t save your other changes while automations were unavailable.")
        default: return String(localized: "The server didn’t save this change. Try again.")
        }
    }
}

extension OCBackground.Settings {
    var scheduleCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .current
        return calendar
    }

    init?(_ value: OCValue) {
        guard let enabled = value["enabled"].bool, let paused = value["paused"].bool,
              let timeZone = value["timeZone"].string, let briefOn = value["briefOn"].bool,
              let briefTime = value["briefTime"].string.flatMap(Self.minutes),
              let checksOn = value["checksOn"].bool, case .array(let times) = value["checkTimes"],
              let quietOn = value["quietOn"].bool,
              let quietStart = value["quietStart"].string.flatMap(Self.minutes),
              let quietEnd = value["quietEnd"].string.flatMap(Self.minutes) else { return nil }
        let checkTimes = times.compactMap { $0.string.flatMap(Self.minutes) }
        guard !checkTimes.isEmpty, checkTimes.count == times.count else { return nil }
        self.init(enabled: enabled, paused: paused, model: OCModelReference(configured: value["model"]),
                  timeZone: timeZone, briefOn: briefOn, briefTime: briefTime, checksOn: checksOn,
                  checkTimes: checkTimes.sorted(), quietOn: quietOn, quietStart: quietStart, quietEnd: quietEnd,
                  quietAllowQuestions: value["quietAllowQuestions"].bool, quietAllowApprovals: value["quietAllowApprovals"].bool,
                  fallback: value.object["fallback"].map { OCModelReference(configured: $0).map(OCBackground.Fallback.model) ?? OCBackground.Fallback.off },
                  textsOn: value["textsOn"].bool, watchOn: value["watchOn"].bool)
    }

    static func minutes(_ time: String) -> Int? {
        let parts = time.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 2 }), let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    static func stored(_ minutes: Int) -> String {
        let hour = minutes / 60, minute = minutes % 60
        return (hour < 10 ? "0" : "") + "\(hour):" + (minute < 10 ? "0" : "") + "\(minute)"
    }

    /// Only what differs, so a change here can't undo a different setting.
    func changes(from old: Self) -> OCValue {
        var body: OCValue = [:]
        if enabled != old.enabled { body["enabled"] = .bool(enabled) }
        if paused != old.paused { body["paused"] = .bool(paused) }
        if model != old.model { body["model"] = model?.configured(preserving: .null) ?? .null }
        if timeZone != old.timeZone { body["timeZone"] = .string(timeZone) }
        if briefOn != old.briefOn { body["briefOn"] = .bool(briefOn) }
        if briefTime != old.briefTime { body["briefTime"] = .string(Self.stored(briefTime)) }
        if checksOn != old.checksOn { body["checksOn"] = .bool(checksOn) }
        if checkTimes != old.checkTimes { body["checkTimes"] = .array(checkTimes.map { .string(Self.stored($0)) }) }
        if quietOn != old.quietOn { body["quietOn"] = .bool(quietOn) }
        if quietStart != old.quietStart { body["quietStart"] = .string(Self.stored(quietStart)) }
        if quietEnd != old.quietEnd { body["quietEnd"] = .string(Self.stored(quietEnd)) }
        if let quietAllowQuestions, old.quietAllowQuestions != nil, quietAllowQuestions != old.quietAllowQuestions {
            body["quietAllowQuestions"] = .bool(quietAllowQuestions)
        }
        if let quietAllowApprovals, old.quietAllowApprovals != nil, quietAllowApprovals != old.quietAllowApprovals {
            body["quietAllowApprovals"] = .bool(quietAllowApprovals)
        }
        if let fallback, fallback != old.fallback {
            body["fallback"] = fallback.reference?.configured(preserving: .null) ?? .null
        }
        if let textsOn, textsOn != old.textsOn { body["textsOn"] = .bool(textsOn) }
        if let watchOn, watchOn != old.watchOn { body["watchOn"] = .bool(watchOn) }
        return body
    }

    /// These settings with what the owner changed after `old`.
    func applying(_ newer: Self, since old: Self) -> Self {
        applying(newer, since: old, checkingConflicts: false).settings
    }

    fileprivate func applying(_ newer: Self, since old: Self, checkingConflicts: Bool) -> (settings: Self, conflicted: Bool) {
        var result = self
        var conflicted = false
        func carry<Value: Equatable>(_ field: WritableKeyPath<Self, Value>) {
            let local = newer[keyPath: field], baseline = old[keyPath: field], remote = self[keyPath: field]
            guard local != baseline else { return }
            if checkingConflicts, remote != baseline, remote != local { conflicted = true }
            else { result[keyPath: field] = local }
        }
        carry(\.enabled)
        carry(\.paused)
        carry(\.model)
        carry(\.timeZone)
        carry(\.briefOn)
        carry(\.briefTime)
        carry(\.checksOn)
        if checkingConflicts, checkTimes != old.checkTimes, newer.checkTimes != old.checkTimes, checkTimes != newer.checkTimes {
            if let times = mergingCheckTimes(newer, since: old) {
                result.checkTimes = times
            } else {
                conflicted = true
            }
        } else {
            carry(\.checkTimes)
        }
        carry(\.quietOn)
        carry(\.quietStart)
        carry(\.quietEnd)
        if quietAllowQuestions != nil { carry(\.quietAllowQuestions) }
        if quietAllowApprovals != nil { carry(\.quietAllowApprovals) }
        carry(\.fallback)
        carry(\.textsOn)
        carry(\.watchOn)
        return (result, conflicted)
    }

    private func mergingCheckTimes(_ newer: Self, since old: Self) -> [Int]? {
        // The minute picker and the hour chips are independent controls.
        let minute = newer.checkMinute == old.checkMinute ? checkMinute : newer.checkMinute
        guard checkMinute == old.checkMinute || checkMinute == minute else { return nil }

        func hours(in settings: Self) -> Set<Int>? {
            let hours = Set(settings.checkTimes.map { $0 / 60 })
            // Only merge lists that round-trip through one time per hour.
            guard hours.count == settings.checkTimes.count,
                  settings.checkTimes.allSatisfy({ $0 % 60 == settings.checkMinute }) else { return nil }
            return hours
        }
        guard let baseline = hours(in: old), let local = hours(in: newer), let remote = hours(in: self) else { return nil }
        let merged = remote.subtracting(baseline.subtracting(local)).union(local.subtracting(baseline))
        guard (1...Self.mostChecks).contains(merged.count) else { return nil }
        return merged.sorted().map { $0 * 60 + minute }
    }

    func isQuiet(_ time: Int) -> Bool {
        guard quietOn else { return false }
        return quietStart <= quietEnd ? time >= quietStart && time < quietEnd : time >= quietStart || time < quietEnd
    }

    /// One schedule covers every check-in, so they all share this minute.
    var checkMinute: Int {
        get { (checkTimes.first ?? 0) % 60 }
        set { checkTimes = checkTimes.map { $0 / 60 * 60 + newValue } }
    }

    static let mostChecks = 12

    func hasCheck(at hour: Int) -> Bool { checkTimes.contains { $0 / 60 == hour } }

    /// The server needs one to twelve times.
    func canToggleCheck(at hour: Int) -> Bool {
        hasCheck(at: hour) ? checkTimes.count > 1 : checkTimes.count < Self.mostChecks
    }

    mutating func toggleCheck(at hour: Int) {
        guard canToggleCheck(at: hour) else { return }
        if hasCheck(at: hour) { checkTimes.removeAll { $0 / 60 == hour } }
        else { checkTimes = (checkTimes + [hour * 60 + checkMinute]).sorted() }
    }

    /// Hours outside quiet hours, plus any chosen earlier.
    var checkHours: [Int] { (0..<24).filter { hasCheck(at: $0) || !isQuiet($0 * 60 + checkMinute) } }
}

extension OCScheduleItem {
    private static let backgroundTool = "unbound_proactive_due"
    private static let textsTool = "unbound_proactive_texts"

    /// Set for the schedules that Proactive settings manage.
    var background: OCBackground.Kind? {
        guard raw["action"]["type"].string == "code", let code = raw["action"]["code"].string else { return nil }
        if code.contains(Self.textsTool) { return .texts }
        guard code.contains(Self.backgroundTool) else { return nil }
        return code.contains("\"brief\"") ? .brief : code.contains("\"check\"") ? .check : nil
    }

    /// The latest run, when the server skipped it for a reason the owner should know.
    var skipped: (at: Date?, problem: String)? {
        guard let background, background != .texts, let reason = raw["state"]["skipped"].string,
              let problem = OCBackground.problem(reason) else { return nil }
        return (raw["state"]["at"].string.flatMap(Self.stamp) ?? last, problem)
    }

    private static func stamp(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }

    func backgroundActivity(paused: Bool?) -> String {
        if paused == true || status == "paused" { return String(localized: "Paused.") }
        guard let skipped else { return activity(showNext: paused == false) }
        let line = skipped.at.map { String(localized: "Skipped \(Self.moment($0)).") } ?? String(localized: "The last run was skipped.")
        return [line, skipped.problem].joined(separator: " ")
    }
}

extension OCProactiveClient {
    /// Nil where the server has no plugin that offers these settings.
    func background(directory: String) async throws -> OCBackground? {
        do { return try OCBackground(try await call("getBackground", directory: directory)) }
        catch let error as OCError where error.rpcUnavailable || [400, 404, 405, 501].contains(error.status ?? 0) {
            return nil
        }
    }

    func updateBackground(directory: String, changes: OCValue, revision: Int) async throws -> OCBackground {
        let result = try await call("updateBackground", directory: directory,
                                    input: ["settings": changes, "expectedRevision": .number(Decimal(revision))])
        guard result["ok"].bool == true else {
            throw OCBackgroundRefusal(reason: result["error"].string ?? "")
        }
        return try OCBackground(result)
    }

    /// Why the model can't be used now, or nil when it can.
    func backgroundProblem(directory: String, model: OCModelReference) async throws -> String? {
        let result = try await call("checkBackgroundModel", directory: directory, input: ["model": .string(model.key)])
        return result["blocked"].string.flatMap(OCBackground.problem)
    }
}

struct OCBackgroundRefusal: LocalizedError {
    let reason: String
    var errorDescription: String? { OCBackground.explain(reason) }
}

/// Saves each change shortly after it's made. A save in progress finishes even when the page closes.
@MainActor @Observable
final class OCBackgroundEditor {
    let api: OCAPI
    let session: OCSession
    private(set) var state: OCBackground?
    private(set) var draft: OCBackground.Settings?
    private(set) var schedules: [OCScheduleItem] = []
    private(set) var catalog: OCModelCatalog?
    /// Nil while we have no answer about which providers charge for each use.
    private var payPerUse: Set<String>?
    private var readID: UUID?
    var reading: Bool { readID != nil }
    private(set) var saving = false
    private(set) var resuming = false
    private(set) var unavailable = false
    private(set) var modelProblem: String?
    private(set) var fallbackProblem: String?
    /// The chosen model works now, so an earlier skipped run no longer needs attention.
    private var modelWorks = false
    private(set) var issue: String?
    @ObservationIgnored private var editVersion = 0
    @ObservationIgnored private var modelCheck = 0
    @ObservationIgnored private var fallbackCheck = 0
    @ObservationIgnored private var refreshAfterSave = false
    @ObservationIgnored private var scheduleReadID: UUID?
    private let pause: Duration

    init(api: OCAPI, session: OCSession, pause: Duration = .milliseconds(600)) {
        self.api = api
        self.session = session
        self.pause = pause
    }

    private var client: OCProactiveClient { OCProactiveClient(api: api) }
    private var directory: String { session.directory ?? "" }

    var models: [OCModelOption] {
        guard let payPerUse else { return [] }
        return (catalog?.models ?? []).filter { !payPerUse.contains($0.reference.providerID) }
    }
    var canClose: Bool { !saving && !resuming }
    var pausedSchedules: [OCScheduleItem] { schedules.filter { $0.status == "paused" } }
    var next: Date? { schedules.filter { $0.status == "active" && $0.background != .texts }.compactMap(\.next).min() }
    var skip: (kind: OCBackground.Kind, problem: String)? {
        let latest = schedules.filter { $0.background != .texts }.max { ($0.last ?? .distantPast) < ($1.last ?? .distantPast) }
        guard let latest, let kind = latest.background, let skipped = latest.skipped, !modelWorks else { return nil }
        return (kind, skipped.problem)
    }

    func load() async {
        guard !Task.isCancelled else { return }
        if saving {
            refreshAfterSave = true
        } else {
            _ = await read()
        }
    }

    /// Returns whether this refresh reached the schedule read.
    private func read(afterSave: Bool = false) async -> Bool {
        let ticket = UUID()
        let version = editVersion
        readID = ticket
        defer { if readID == ticket { readID = nil } }
        do {
            let response = try await client.background(directory: directory)
            guard readID == ticket, !Task.isCancelled else { return false }
            guard let found = response else {
                if editVersion == version, !saving || afterSave { unavailable = true }
                return false
            }
            unavailable = false
            if afterSave || (!saving && editVersion == version), found.revision >= (state?.revision ?? -1) {
                let refreshed = draft != nil
                var next = found.settings
                if afterSave, let draft, let state {
                    let merged = next.applying(draft, since: state.settings, checkingConflicts: true)
                    next = merged.settings
                    if merged.conflicted { issue = OCBackground.explain("settings_conflict") }
                }
                state = found
                setDraft(next, recheck: refreshed)
                if !afterSave { issue = nil }
            }
            await readSchedules(for: ticket)
            guard readID == ticket, !Task.isCancelled else { return true }
            if skip != nil, editVersion == version, !saving || afterSave { check(draft?.model) }
            if catalog == nil || payPerUse == nil {
                async let models = try? await OCModelClient(api: api).catalog(directory: directory)
                async let paid = try? await OCIntegrationAuth(api: api, directory: directory).payPerUseProviders()
                let (found, charged) = await (models, paid)
                guard readID == ticket, !Task.isCancelled else { return true }
                payPerUse = charged
                catalog = found ?? catalog
                if charged == nil, catalog != nil, !Task.isCancelled, editVersion == version, !saving || afterSave, issue == nil {
                    issue = String(localized: "Couldn’t check model costs. Reopen Proactive to try again.")
                }
            }
            return true
        } catch {
            if readID == ticket, !Task.isCancelled, editVersion == version, !saving || afterSave, !afterSave || issue == nil {
                issue = OCServerSelection.explain(error)
            }
            return false
        }
    }

    private func readSchedules(for ticket: UUID? = nil) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        scheduleReadID = request
        guard let items = try? await OCScheduleItem.read(api, sessionID: session.id),
              scheduleReadID == request, !Task.isCancelled, ticket == nil || ticket == readID else { return }
        schedules = items.filter { $0.background != nil }
    }

    func edit(_ change: (inout OCBackground.Settings) -> Void) {
        guard var next = draft else { return }
        change(&next)
        guard next != draft else { return }
        editVersion += 1
        setDraft(next)
        issue = nil
        guard !saving else { return }
        saving = true
        Task { await save() }
    }

    private func setDraft(_ next: OCBackground.Settings?, recheck: Bool = true) {
        let previous = draft
        draft = next
        if next?.model != previous?.model {
            if recheck {
                check(next?.model)
            } else {
                modelCheck += 1
                modelProblem = nil
                modelWorks = false
            }
        }
        if next?.fallback != previous?.fallback {
            if recheck {
                checkFallback(next?.fallback)
            } else {
                fallbackCheck += 1
                fallbackProblem = nil
            }
        }
    }

    private func check(_ model: OCModelReference?) {
        modelCheck += 1
        let ticket = modelCheck
        modelProblem = nil
        modelWorks = false
        guard let model else { return }
        Task {
            // An unanswered check says nothing either way.
            do {
                let problem = try await client.backgroundProblem(directory: directory, model: model)
                guard draft?.model == model, modelCheck == ticket else { return }
                modelProblem = problem
                modelWorks = problem == nil
            } catch {}
        }
    }

    private func checkFallback(_ fallback: OCBackground.Fallback?) {
        fallbackCheck += 1
        let ticket = fallbackCheck
        fallbackProblem = nil
        guard let model = fallback?.reference else { return }
        Task {
            guard let problem = try? await client.backgroundProblem(directory: directory, model: model),
                  draft?.fallback == fallback, fallbackCheck == ticket else { return }
            fallbackProblem = problem
        }
    }

    private func save() async {
        repeat {
            while !refreshAfterSave, let state, let wanted = draft, wanted != state.settings {
                // A wheel or a row of taps settles before anything is sent.
                if pause != .zero { try? await Task.sleep(for: pause) }
                guard !refreshAfterSave, draft == wanted else { continue }
                do {
                    let saved = try await client.updateBackground(
                        directory: directory, changes: wanted.changes(from: state.settings), revision: state.revision)
                        .keeping(runsOf: state)
                    self.state = saved
                    setDraft(draft.map { saved.settings.applying($0, since: wanted) } ?? saved.settings)
                } catch {
                    await recover(from: error, wanted: wanted, before: state)
                }
            }
            if !refreshAfterSave { await readSchedules() }
            // A queued refresh must settle before another edit can use its revision.
            while refreshAfterSave {
                refreshAfterSave = false
                if !(await read(afterSave: true)) { await readSchedules() }
            }
        } while state != nil && draft != state?.settings
        saving = false
    }

    /// A lost answer doesn't mean a lost change, so the server's copy decides.
    private func recover(from error: Error, wanted: OCBackground.Settings, before: OCBackground) async {
        let current = try? await client.background(directory: directory)
        let settled = current ?? before
        state = settled
        // What the owner changed in the meantime still gets its own try.
        setDraft(draft.map { settled.settings.applying($0, since: wanted) } ?? settled.settings)
        if settled.settings != wanted {
            issue = error is OCBackgroundRefusal ? error.localizedDescription : OCServerSelection.explain(error)
        }
    }

    func resume() async {
        guard !resuming else { return }
        resuming = true
        issue = nil
        defer { resuming = false }
        do {
            for item in pausedSchedules { try await OCScheduleAction.resume.perform(on: item, api: api, sessionID: session.id) }
        } catch {
            await readSchedules()
            issue = OCScheduleAction.explain(error)
            return
        }
        await readSchedules()
        edit { $0.paused = false }
    }
}

private extension OCBackground {
    /// A save answers with the settings only.
    func keeping(runsOf old: Self) -> Self {
        var copy = self
        copy.lastBrief = lastBrief ?? old.lastBrief
        copy.lastCheck = lastCheck ?? old.lastCheck
        return copy
    }
}

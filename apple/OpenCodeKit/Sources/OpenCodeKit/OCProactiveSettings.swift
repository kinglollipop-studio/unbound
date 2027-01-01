import SwiftUI

/// Everything Proactive does, on one page: the model it uses, what it does and when, and its suggestions in chats.
struct OCProactiveSettings: View {
    let api: OCAPI
    /// The Everything conversation. Without one there is nothing to run the brief in.
    let session: OCSession?
    /// Holds the choices this device keeps. Nil where only the server's settings belong.
    var workspace: OCWorkspace?
    var done: (@MainActor () -> Void)?

    // The page that opens this one holds plain values only, so the two never redraw each other.
    var body: some View {
        if let session {
            OCProactiveForm(api: api, session: session, workspace: workspace, done: done)
        } else {
            OCSettingsScroll(title: String(localized: "Proactive")) {
                Text("Open Everything once, and the morning brief and check-ins can be set up here.")
                    .padding(.horizontal, 16)
                if let workspace { OCSuggestionSettings(workspace: workspace) }
            }
        }
    }
}

private struct OCProactiveForm: View {
    let workspace: OCWorkspace?
    let done: (@MainActor () -> Void)?
    @State private var editor: OCBackgroundEditor
    @State private var choosing: Choice?
    @State private var plugins = OCPluginCatalogState()
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    private enum Choice: String, Identifiable {
        case model, fallback
        var id: Self { self }
    }

    init(api: OCAPI, session: OCSession, workspace: OCWorkspace?, done: (@MainActor () -> Void)?) {
        self.workspace = workspace
        self.done = done
        _editor = State(initialValue: OCBackgroundEditor(api: api, session: session))
    }

    var body: some View {
        let read = OCCatalogChanges.scheduleRead(in: editor.session.directory ?? "", catalogs: catalogs,
                                                 active: phase == .active)
        return OCSettingsScroll(title: String(localized: "Proactive")) {
            if let settings = editor.draft {
                OCSettingsCard { status(settings) }
                if let issue = editor.issue { problem(issue) }
                models(settings)
                jobs(settings)
                if let workspace { OCSuggestionSettings(workspace: workspace) }
            } else if editor.unavailable {
                missing
            } else if let issue = editor.issue {
                problem(issue)
                Button("Try again") { Task { await editor.load() } }.padding(.horizontal, 16)
            } else {
                ProgressView("Checking settings…").frame(maxWidth: .infinity).padding(.vertical, 24)
            }
        }
        .task(id: read) { if read != nil { await editor.load() } }
        .refreshable { await editor.load() }
        .toolbar {
            if let done {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { done() }.disabled(!editor.canClose)
                }
            }
        }
        .ocPage($choosing) { choice in picker(choice).ocEscapeGoesBack() }
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
            .padding(.horizontal, 16)
            .accessibilityIdentifier("brief.issue")
    }

    /// The server lacks the plugin, or runs one from before these settings.
    @ViewBuilder private var missing: some View {
        Text("Proactive isn’t running on this server yet. It writes the morning brief, checks in when something needs you and suggests next steps.")
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16)
        if let plugin = OCPlugin.unbound("proactive") {
            OCSettingsGroup {
                OCPluginRow(plugin: plugin, title: String(localized: "Set up Proactive"), api: editor.api,
                            directory: editor.session.directory ?? "", state: plugins)
            }
            .onChange(of: plugins.snapshot?.runs(plugin)) { _, runs in
                if runs == true { Task { await editor.load() } }
            }
        }
    }

    private func status(_ settings: OCBackground.Settings) -> some View {
        let words = OCBriefStatus(settings, next: editor.next, lastBrief: editor.state?.lastBrief,
                                  lastCheck: editor.state?.lastCheck, skip: editor.skip,
                                  schedulePaused: !editor.pausedSchedules.isEmpty)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: words.title).font(.body.weight(.semibold))
                    .foregroundStyle(words.warns ? palette.warn : palette.ink)
                Text(verbatim: words.detail).font(.subheadline).foregroundStyle(palette.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("brief.status")
            switch words.action {
            case .turnOn:
                Button { editor.edit { $0.enabled = true; $0.paused = false } } label: { tall(Text("Turn on")) }
                    .ocProminent().disabled(settings.model == nil)
                    .accessibilityIdentifier("brief.turnOn")
            case .resume:
                Button { Task { await editor.resume() } } label: { tall(Text("Resume")) }
                    .ocProminent().accessibilityIdentifier("brief.resume")
            case .pause:
                Button { editor.edit { $0.paused = true } } label: { tall(Text("Pause")) }
                    .buttonStyle(.bordered).foregroundStyle(palette.ink)
                    .accessibilityIdentifier("brief.pause")
            }
        }
        .buttonBorderShape(.capsule)
        .padding(.horizontal, 16).padding(.vertical, 13)
    }

    /// With the button's own padding, a finger gets the full 44 points.
    private func tall(_ label: some View) -> some View {
        #if os(iOS)
        label.frame(minHeight: 32)
        #else
        label
        #endif
    }

    // MARK: Models

    private func models(_ settings: OCBackground.Settings) -> some View {
        OCSettingsGroup(String(localized: "Model"), note: settings.fallback == nil
                        ? String(localized: "With an OpenAI model, runs stop when your ChatGPT plan is almost used up, so they never spend credits.")
                        : String(localized: "One model for all Proactive jobs. The backup takes over if that model can’t run. Neither one spends credits.")) {
            modelRow(String(localized: "Model"), settings.model, empty: String(localized: "Choose"),
                     problem: editor.skip == nil ? editor.modelProblem : nil, opens: .model)
                .accessibilityIdentifier("brief.model")
            if let fallback = settings.fallback {
                modelRow(String(localized: "Backup model"), fallback.reference, empty: String(localized: "None"),
                         problem: fallback.reference == nil ? nil : editor.fallbackProblem, opens: .fallback)
                    .accessibilityIdentifier("brief.fallback")
            }
        }
    }

    private func modelRow(_ title: String, _ model: OCModelReference?, empty: String, problem: String?, opens: Choice) -> some View {
        Button { choosing = opens } label: {
            OCSettingsLine(title: title, value: model.map { editor.catalog?.displayName($0) ?? $0.title } ?? empty, warning: problem)
        }
        .buttonStyle(.plain).disabled(editor.catalog == nil)
    }

    private func picker(_ choice: Choice) -> OCModelChoiceSheet {
        let model = editor.draft?.model, fallback = editor.draft?.fallback?.reference
        switch choice {
        case .model:
            return OCModelChoiceSheet(isPage: true, title: String(localized: "Proactive model"), models: editor.models,
                                      selected: model, automaticTitle: nil, profile: editor.api.baseURL.absoluteString,
                                      nativeDefault: editor.catalog?.nativeDefault, showsDefault: false) { picked in
                if let picked {
                    editor.edit {
                        $0.model = picked
                        if $0.fallback == .model(picked) { $0.fallback = .off }
                    }
                }
            }
        case .fallback:
            return OCModelChoiceSheet(isPage: true, title: String(localized: "Backup model"),
                                      models: editor.models.filter { $0.id != model?.key },
                                      selected: fallback, automaticTitle: String(localized: "No backup model"),
                                      profile: editor.api.baseURL.absoluteString, showsDefault: false) { picked in
                editor.edit { $0.fallback = picked.map(OCBackground.Fallback.model) ?? OCBackground.Fallback.off }
            }
        }
    }

    // MARK: What it does

    @ViewBuilder private func jobs(_ settings: OCBackground.Settings) -> some View {
        let zone = OCScheduleItem.city(settings.scheduleCalendar.timeZone)
        OCSettingsGroup(String(localized: "What it does")) {
            OCSettingsSwitch(title: String(localized: "Morning brief"),
                             note: String(localized: "What changed, what needs you and today’s plans"),
                             isOn: switchFor(\.briefOn), id: "brief.on")
            if settings.enabled, settings.briefOn {
                time(String(localized: "Time (\(zone))"), \.briefTime, settings: settings, id: "brief.time")
            }
        }
        .disabled(!settings.enabled)
        OCSettingsGroup {
            OCSettingsSwitch(title: String(localized: "Check-ins"), note: String(localized: "A message only when something needs you"),
                             isOn: switchFor(\.checksOn), id: "brief.checks")
            if settings.enabled, settings.checksOn {
                NavigationLink { OCCheckTimes(editor: editor) } label: {
                    OCSettingsLine(title: String(localized: "Times"),
                                   note: String(localized: "\(OCScheduleTiming.clocks(settings.checkTimes)) in \(zone)"))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("brief.times")
            }
        }
        .disabled(!settings.enabled)
        if let on = settings.textsOn {
            OCSettingsGroup(note: String(localized: "This setting doesn’t send texts.")) {
                OCSettingsSwitch(title: String(localized: "Suggestions for new texts"),
                                 note: String(localized: "Suggests a next step when someone needs something from you"),
                                 isOn: Binding { settings.enabled && on } set: { on in editor.edit { $0.textsOn = on } },
                                 id: "brief.texts")
            }
            .disabled(!settings.enabled)
        }
        if let on = settings.watchOn {
            OCSettingsGroup {
                OCSettingsSwitch(title: String(localized: "Flag stuck work"),
                                 note: String(localized: "Speaks up when a task goes quiet or fails"),
                                 isOn: Binding { settings.enabled && on } set: { on in editor.edit { $0.watchOn = on } },
                                 id: "brief.watch")
            }
            .disabled(!settings.enabled)
        }
        OCSettingsGroup {
            OCSettingsSwitch(title: String(localized: "Quiet hours"),
                             note: quietHoursNote(settings),
                             isOn: Binding { settings.quietOn } set: { on in editor.edit { $0.quietOn = on } }, id: "brief.quiet")
            if settings.quietOn {
                time(String(localized: "From (\(zone))"), \.quietStart, settings: settings, id: "brief.quiet.from")
                time(String(localized: "To (\(zone))"), \.quietEnd, settings: settings, id: "brief.quiet.to")
                if let on = settings.quietAllowQuestions {
                    OCSettingsSwitch(title: String(localized: "Questions"),
                                     note: String(localized: "Deliver during quiet hours."),
                                     isOn: Binding { on } set: { on in editor.edit { $0.quietAllowQuestions = on } },
                                     id: "brief.quiet.questions")
                }
                if let on = settings.quietAllowApprovals {
                    OCSettingsSwitch(title: String(localized: "Approval requests"),
                                     note: String(localized: "Deliver during quiet hours."),
                                     isOn: Binding { on } set: { on in editor.edit { $0.quietAllowApprovals = on } },
                                     id: "brief.quiet.approvals")
                }
            }
        }
    }

    private func quietHoursNote(_ settings: OCBackground.Settings) -> String {
        if editor.state?.legacyQuietAlertsDisabled == true {
            return String(localized: "Update Proactive to hold alerts during quiet hours.")
        }
        guard let ready = editor.state?.quietAlertsReady else {
            return String(localized: "Skip Proactive check-ins during these hours.")
        }
        if settings.quietOn, settings.quietStart != settings.quietEnd, !ready {
            return String(localized: "Alerts aren’t being held. The catch-up schedule is unavailable.")
        }
        return String(localized: "Hold alerts and skip check-ins during these hours.")
    }

    /// Nothing runs while the feature is off, so its switches say so.
    private func switchFor(_ setting: WritableKeyPath<OCBackground.Settings, Bool>) -> Binding<Bool> {
        Binding {
            editor.draft.map { $0.enabled && $0[keyPath: setting] } ?? false
        } set: { on in
            editor.edit { $0[keyPath: setting] = on }
        }
    }

    private func time(_ name: String, _ setting: WritableKeyPath<OCBackground.Settings, Int>,
                      settings: OCBackground.Settings, id: String) -> some View {
        let calendar = settings.scheduleCalendar
        return OCSettingsControl(title: name) {
            DatePicker(selection: Binding {
                let minutes = editor.draft?[keyPath: setting] ?? settings[keyPath: setting]
                return OCScheduleTiming.date(minutes / 60, minutes % 60, calendar: calendar)
            } set: { date in
                editor.edit {
                    guard $0.timeZone == settings.timeZone else { return }
                    $0[keyPath: setting] = OCScheduleTiming.minutes(from: date, calendar: calendar)
                }
            }, displayedComponents: .hourAndMinute) { Text(verbatim: name) }
                .environment(\.calendar, calendar)
                .environment(\.timeZone, calendar.timeZone)
                .labelsHidden().fixedSize()
                .accessibilityIdentifier(id)
        }
    }
}

/// What Proactive offers inside chats. Kept on this device.
private struct OCSuggestionSettings: View {
    @Bindable var workspace: OCWorkspace

    var body: some View {
        OCSettingsGroup(String(localized: "On this device")) {
            OCSettingsSwitch(title: String(localized: "Suggest next steps"), note: String(localized: "After a reply"),
                             isOn: $workspace.showsFollowUps, id: "proactive.followUps")
            if workspace.showsFollowUps {
                OCSettingsSwitch(title: String(localized: "Suggest more often"), isOn: $workspace.moreProactive, id: "proactive.more")
            }
        }
    }
}

struct OCBriefStatus: Equatable {
    enum Action { case turnOn, pause, resume }
    var title: String
    var detail: String
    var action: Action
    var warns = false

    init(_ settings: OCBackground.Settings, next: Date?, lastBrief: Date?, lastCheck: Date?,
         skip: (kind: OCBackground.Kind, problem: String)?, schedulePaused: Bool) {
        if !settings.enabled {
            title = String(localized: "Off")
            detail = settings.model == nil ? String(localized: "Choose a model below, then choose Turn on.")
                : String(localized: "Turn on to get a morning brief, check-ins and suggestions.")
            action = .turnOn
            return
        }
        if settings.paused || schedulePaused {
            title = String(localized: "Paused")
            detail = settings.paused ? String(localized: "Nothing runs until you resume.")
                : String(localized: "A schedule was paused. Resume to start it again.")
            action = .resume
            return
        }
        action = .pause
        let textsOn = settings.textsOn == true
        let watchOn = settings.watchOn == true
        guard settings.briefOn || settings.checksOn else {
            if textsOn && watchOn {
                title = String(localized: "On")
                detail = String(localized: "Watching new texts and stuck work.")
            } else if textsOn {
                title = String(localized: "On")
                detail = String(localized: "Watching new texts.")
            } else if watchOn {
                title = String(localized: "On")
                detail = String(localized: "Watching stuck work.")
            } else {
                title = String(localized: "Nothing scheduled")
                detail = String(localized: "Turn on the brief or check-ins below.")
            }
            return
        }
        let time = next.map { OCScheduleItem.moment($0) }
        if let skip {
            title = skip.kind == .brief ? String(localized: "Last brief skipped") : String(localized: "Last check-in skipped")
            detail = [skip.problem, time.map { String(localized: "It tries again \($0).") }].compactMap { $0 }.joined(separator: " ")
            warns = true
            return
        }
        title = time.map { String(localized: "Next: \($0)") } ?? String(localized: "On")
        if let lastBrief { detail = String(localized: "The last brief ran \(OCScheduleItem.moment(lastBrief)).") }
        else if let lastCheck { detail = String(localized: "The last check-in ran \(OCScheduleItem.moment(lastCheck)).") }
        else { detail = String(localized: "Has not run yet.") }
    }
}

private struct OCCheckTimes: View {
    let editor: OCBackgroundEditor
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Form {
            if let settings = editor.draft {
                let zone = OCScheduleItem.city(settings.scheduleCalendar.timeZone)
                Section {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 130 : 72), spacing: 7)], spacing: 7) {
                        ForEach(settings.checkHours, id: \.self) { chip($0, settings) }
                    }
                    .padding(.vertical, 6)
                } header: {
                    Text("Choose the hours in \(zone). All check-ins run at the same minute.")
                        .font(.subheadline).foregroundStyle(palette.muted).textCase(nil)
                }
                Section {
                    Picker("Minutes past the hour", selection: Binding { settings.checkMinute } set: { minute in
                        editor.edit { $0.checkMinute = minute }
                    }) {
                        ForEach(Set(stride(from: 0, to: 60, by: 5)).union([settings.checkMinute]).sorted(), id: \.self) {
                            Text($0, format: .number.precision(.integerLength(2))).tag($0)
                        }
                    }
                    .accessibilityIdentifier("brief.minute")
                } footer: {
                    Text(verbatim: summary(settings, zone: zone))
                }
                if let issue = editor.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
                }
            }
        }
        .ocForm()
        .navigationTitle("Check-in times")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .ocEscapeGoesBack()
    }

    private func summary(_ settings: OCBackground.Settings, zone: String) -> String {
        let quiet = settings.checkTimes.filter(settings.isQuiet)
        let runs = settings.checkTimes.filter { !settings.isQuiet($0) }
        var lines = [runs.isEmpty ? String(localized: "Every chosen time is in quiet hours, so no check-in runs.")
            : String(localized: "Runs at \(OCScheduleTiming.clocks(runs)) in \(zone).")]
        if !quiet.isEmpty, !runs.isEmpty {
            lines.append(String(localized: "Quiet hours skip \(OCScheduleTiming.clocks(quiet))."))
        }
        if settings.checkTimes.count == OCBackground.Settings.mostChecks {
            lines.append(String(localized: "That is the most check-ins in a day."))
        }
        return lines.joined(separator: " ")
    }

    private func chip(_ hour: Int, _ settings: OCBackground.Settings) -> some View {
        let chosen = settings.hasCheck(at: hour)
        let shape = RoundedRectangle(cornerRadius: 12)
        return Button { editor.edit { $0.toggleCheck(at: hour) } } label: {
            Text(OCScheduleTiming.date(hour, 0), format: .dateTime.hour())
                .font(.subheadline.weight(chosen ? .semibold : .regular))
                .lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(chosen ? palette.primaryButtonForeground : palette.ink)
                .background(chosen ? palette.primaryButtonBackground : palette.subtle, in: shape)
                .overlay { if !chosen { shape.strokeBorder(palette.border, lineWidth: 0.75) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!settings.canToggleCheck(at: hour))
        .accessibilityLabel(OCScheduleTiming.clock(hour, settings.checkMinute))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("brief.hour.\(hour)")
    }
}

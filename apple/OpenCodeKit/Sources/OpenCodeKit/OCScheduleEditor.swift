import SwiftUI

/// Makes a schedule, or changes one in place. OpenCode keeps its history.
struct OCScheduleEditor: View {
    let api: OCAPI
    let session: OCSession
    let item: OCScheduleItem?
    let statusBaseline: OCScheduleItem?
    /// The changes the page around this editor would lose. It keeps them when it changes size, which makes a new editor.
    @Binding var unsaved: OCScheduleDraft?
    /// Shared with the list so in-flight writes block switching schedules and survive size changes.
    @Binding var writing: Bool
    /// Why the last save didn't finish. It survives size changes with the draft.
    @Binding var problem: OCScheduleSave.Problem?
    let cancel: () -> Void
    /// Closes the editor after a change. The text is a problem the list should show.
    let finish: (String?) async -> Void
    let resumed: ((OCScheduleItem) async -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: OCScheduleDraft
    @State private var advanced: Bool
    @State private var deleting = false
    @State private var discarding = false
    #if os(macOS)
    @State private var nameReady = false
    #else
    @FocusState private var naming: Bool
    #endif
    private let original: OCScheduleDraft

    init(api: OCAPI, session: OCSession, item: OCScheduleItem?, statusBaseline: OCScheduleItem?,
         unsaved: Binding<OCScheduleDraft?>,
         writing: Binding<Bool>, problem: Binding<OCScheduleSave.Problem?>,
         resumed: ((OCScheduleItem) async -> Void)? = nil,
         cancel: @escaping () -> Void, finish: @escaping (String?) async -> Void) {
        self.api = api
        self.session = session
        self.item = item
        self.statusBaseline = statusBaseline
        _unsaved = unsaved
        _writing = writing
        _problem = problem
        self.cancel = cancel
        self.finish = finish
        self.resumed = resumed
        let draft = item.map { OCScheduleDraft($0) } ?? OCScheduleDraft()
        original = draft
        let shown = unsaved.wrappedValue ?? draft
        _draft = State(initialValue: shown)
        _advanced = State(initialValue: shown.frequency == .cron)
    }

    var currentItem: OCScheduleItem? { statusBaseline ?? item }

    private var changed: Bool { draft.differs(from: original) }

    private var ready: Bool {
        guard let item else { return draft.ready }
        let named = !draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return changed && (item.sendsPrompt ? draft.ready : named)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $draft.name, prompt: Text("Name").foregroundStyle(palette.muted))
                        #if os(macOS)
                        // A Mac page selects its first field when it opens, so one stray key would replace the name.
                        .disabled(item != nil && !nameReady)
                        .task {
                            try? await Task.sleep(for: .milliseconds(400))
                            nameReady = true
                        }
                        #else
                        .focused($naming)
                        .onAppear { if item == nil, draft.name.isEmpty { naming = true } }
                        #endif
                        .accessibilityIdentifier("schedules.name")
                    if item?.sendsPrompt ?? true {
                        TextField("Prompt", text: $draft.prompt,
                                  prompt: Text("What should Unbound do?").foregroundStyle(palette.muted), axis: .vertical)
                            .lineLimit(3...10)
                            .accessibilityIdentifier("schedules.prompt")
                            .ocShiftReturn()
                    } else if let item {
                        Text(verbatim: item.detail).foregroundStyle(palette.muted)
                    }
                }
                #if os(macOS)
                .labelsHidden()
                #endif
                if item?.hasTimer ?? true {
                    timing
                    custom
                } else if let item {
                    Section("When") { Text(verbatim: item.trigger) }
                }
                if let problem {
                    Label(problem.message, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
                        .accessibilityIdentifier("schedules.error")
                }
                if let currentItem { manage(currentItem) }
            }
            .ocForm()
            .navigationTitle(item == nil ? "New schedule" : "Edit schedule")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: leave)
                        #if os(iOS)
                        .modifier(discardQuestion)
                        #endif
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(!ready)
                        .accessibilityIdentifier("schedules.save")
                }
            }
            #if os(macOS)
            // On a Mac's Cancel button, Escape would answer with Discard instead of Keep editing.
            .modifier(discardQuestion)
            #else
            .ocOnEscape(!writing, perform: leave)
            #endif
        }
        .disabled(writing)
        .interactiveDismissDisabled(writing || changed)
        .onChange(of: draft) { _, draft in unsaved = changed ? draft : nil }
        .onChange(of: item) { _, updated in
            guard let updated, unsaved == nil else { return }
            let fresh = OCScheduleDraft(updated)
            draft = fresh
            advanced = fresh.frequency == .cron
        }
    }

    private func leave() { if changed { discarding = true } else { cancel() } }

    private var discardQuestion: OCDiscardQuestion { OCDiscardQuestion(asking: $discarding, discard: cancel) }

    private var timing: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 220 : 100), spacing: 6)], spacing: 6) {
                ForEach(OCScheduleDraft.Frequency.allCases.filter { $0 != .cron }, id: \.self) { choice in
                    pill(choice)
                }
            }
            .padding(.vertical, 4)
            switch draft.frequency {
            case .once:
                DatePicker("Send", selection: $draft.date, in: Date.now...)
                    .environment(\.timeZone, draft.displayTimeZone)
            case .daily, .weekdays:
                time
            case .weekly:
                weekdays
                time
            case .interval:
                Stepper(value: $draft.count, in: 1...99) {
                    LabeledContent("Every") {
                        Text("\(draft.count) \(draft.unit.title(draft.count))").monospacedDigit()
                    }
                }
                .accessibilityIdentifier("schedules.count")
                Picker("Unit", selection: $draft.unit) {
                    ForEach(OCScheduleTiming.Unit.allCases, id: \.self) { Text($0.title(2).capitalized).tag($0) }
                }
            case .cron: EmptyView()
            }
            if draft.frequency != .interval {
                #if os(iOS)
                NavigationLink {
                    OCTimeZoneList(selection: $draft.timeZone)
                } label: {
                    LabeledContent("Time zone", value: OCTimeZoneList.title(draft.timeZone))
                }
                #else
                OCTimeZonePicker(selection: $draft.timeZone)
                #endif
            }
        } header: {
            Text("When")
        } footer: {
            Text(verbatim: summary)
        }
    }

    private func pill(_ choice: OCScheduleDraft.Frequency) -> some View {
        let selected = draft.frequency == choice
        return Button {
            draft.frequency = choice
            advanced = false
        } label: {
            Text(choice.rawValue)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.75)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 6)
                .padding(.vertical, typeSize.isAccessibilitySize ? 6 : 0)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? palette.primaryButtonForeground : palette.ink)
                .background(selected ? palette.primaryButtonBackground : palette.subtle, in: RoundedRectangle(cornerRadius: 12))
                .overlay { if !selected { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border, lineWidth: 0.75) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("schedules.repeat." + choice.rawValue)
    }

    private var time: some View {
        DatePicker("Time", selection: Binding {
            OCScheduleTiming.date(draft.hour, draft.minute)
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            draft.hour = parts.hour ?? 9
            draft.minute = parts.minute ?? 0
        }, displayedComponents: .hourAndMinute)
        .accessibilityIdentifier("schedules.time")
    }

    private var weekdays: some View {
        let calendar = Calendar.current
        let order = (0..<7).map { ($0 + calendar.firstWeekday - 1) % 7 }
        return HStack(spacing: 4) {
            ForEach(order, id: \.self) { day in
                let selected = draft.days.contains(day)
                Button {
                    if selected { draft.days.remove(day) } else { draft.days.insert(day) }
                } label: {
                    Text(verbatim: calendar.veryShortWeekdaySymbols[day])
                        .font(.subheadline.weight(.semibold)).ocIconSize()
                        .frame(maxWidth: 42, minHeight: 42)
                        .foregroundStyle(selected ? palette.primaryButtonForeground : palette.ink)
                        .background(selected ? palette.primaryButtonBackground : palette.subtle, in: Circle())
                        .overlay { if !selected { Circle().strokeBorder(palette.border, lineWidth: 0.75) } }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(calendar.weekdaySymbols[day])
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }

    private var custom: some View {
        Section {
            DisclosureGroup("Advanced", isExpanded: $advanced) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Cron expression").font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                    TextField("Cron expression", text: Binding {
                        if draft.frequency == .cron { return draft.cron }
                        if case .days? = draft.timing { return draft.timing?.stored ?? "" }
                        return ""
                    } set: { line in
                        draft.cron = line
                        draft.frequency = .cron
                    })
                    .labelsHidden()
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("schedules.cron")
                    Text("For timings the choices above cannot describe. For example, 0 9 * * 1-5 means weekdays at 9:00 AM.")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
            }
            .accessibilityIdentifier("schedules.advanced")
        }
    }

    private func manage(_ item: OCScheduleItem) -> some View {
        Section {
            if item.status == "active", item.hasTimer {
                Button { Task { await perform(.run, on: item) } } label: {
                    // A Label wraps its second line under the picture at large text.
                    let text = VStack(alignment: .leading, spacing: 2) {
                        Text("Run now")
                        Text("Sends it once. The schedule stays the same.").font(.footnote).foregroundStyle(palette.muted)
                    }
                    if typeSize.isAccessibilitySize { text } else { Label { text } icon: { Image(systemName: "play") } }
                }
                .disabled(changed)
                .accessibilityIdentifier("schedules.run")
            }
            if ["active", "paused"].contains(item.status) {
                let active = item.status == "active"
                Button(active ? "Pause" : "Resume", systemImage: active ? "pause" : "play") {
                    Task { await perform(active ? .pause : .resume, on: item) }
                }
                .disabled(changed)
            }
            Button("Delete schedule", systemImage: "trash", role: .destructive) { deleting = true }
                .foregroundStyle(.red)
                .confirmationDialog("Delete this schedule?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Delete schedule", role: .destructive) { Task { await perform(.delete, on: item) } }
                } message: {
                    Text("\(item.name) won’t run again. Messages it already sent stay in the conversation.")
                }
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
    }

    private var summary: String { draft.summary(comparedTo: item == nil ? nil : original) }

    private func save() async {
        guard !writing, ready else { return }
        writing = true
        defer { writing = false }
        let save = OCScheduleSave(draft: draft, api: api, sessionID: session.id)
        if let found = await save.submit(currentItem, after: problem) {
            problem = found
        } else {
            await finish(nil)
        }
    }

    private func perform(_ action: OCScheduleAction, on item: OCScheduleItem) async {
        guard !writing else { return }
        writing = true
        defer { writing = false }
        do {
            let updated = try await action.perform(on: item, api: api, sessionID: session.id)
            if let resumed, let item = action.resumed(item, updated) { await resumed(item) }
            else { await finish(nil) }
        } catch {
            let message = OCScheduleAction.explain(error)
            if changed {
                problem = .init(message: message, attempt: problem?.attempt, newer: problem?.newer)
            } else {
                await finish(message)
            }
        }
    }
}

/// Saves the editor's draft. When the answer gets lost, it looks at the server before it says how the save went.
@MainActor
struct OCScheduleSave {
    let draft: OCScheduleDraft
    let api: OCAPI
    let sessionID: String

    enum Outcome: Equatable {
        case saved, failed(Problem)
        /// Someone else changed the schedule. The owner's changes can still go on top of this version.
        case changed(OCScheduleItem, attempt: Attempt? = nil)
    }

    struct Problem: Equatable {
        let message: String
        var attempt: Attempt?
        /// The version the owner was asked to acknowledge with Save again.
        var newer: OCScheduleItem?
    }

    /// A new schedule that OpenCode never confirmed. It can still turn up later.
    struct Attempt: Equatable {
        enum Match { case missing, found(OCScheduleItem), uncertain }

        let draft: OCScheduleDraft
        let body: OCValue
        /// The schedules that were there before it.
        let known: Set<String>
        var recovered: OCScheduleItem?

        func match(in items: [OCScheduleItem]) -> Match {
            let added = items.filter { !known.contains($0.id) }
            guard let candidate = added.first else { return .missing }
            // OpenCode assigns the ID. Another new row could be this schedule after a concurrent edit.
            guard added.count == 1, OCScheduleDraft.matchesCreate(body, in: candidate) else { return .uncertain }
            return .found(candidate)
        }
    }

    static let unreachable = String(localized: "Couldn’t reach the server. Your changes are kept here.")
    static let unchanged = String(localized: "Couldn’t confirm the save. Nothing changed on the server so far. Try Save again.")
    static let review = String(localized: "Couldn’t confirm the save. Check the schedule list.")

    func submit(_ item: OCScheduleItem?, after previous: Problem?) async -> Problem? {
        let outcome = if let item {
            await update(item, seen: previous?.newer)
        } else {
            await create(after: previous?.attempt, seen: previous?.newer)
        }
        switch outcome {
        case .saved: return nil
        case .failed(var problem):
            problem.newer = previous?.newer
            return problem
        case .changed(let current, let attempt):
            return .init(message: String(localized: "This schedule changed somewhere else. Save again to add your changes to it."),
                         attempt: attempt, newer: current)
        }
    }

    func create(after earlier: Attempt?, seen: OCScheduleItem? = nil) async -> Outcome {
        if let earlier, let recovered = earlier.recovered {
            return await recover(recovered, attempt: earlier, seen: seen)
        }
        let payload = Result { try draft.payload(sessionID: sessionID) }
        if earlier == nil, case .failure(let error) = payload {
            return .failed(.init(message: error.localizedDescription))
        }
        let items: [OCScheduleItem]
        do { items = try await OCScheduleItem.read(api, sessionID: sessionID) }
        catch { return .failed(.init(message: explain(error), attempt: earlier)) }

        if var earlier {
            switch earlier.match(in: items) {
            case .missing: break
            case .uncertain: return .failed(.init(message: Self.review, attempt: earlier))
            case .found(let item):
                guard draft.differs(from: earlier.draft) else { return .saved }
                earlier.recovered = item
                return await recover(item, attempt: earlier, seen: nil)
            }
        }

        let body: OCValue
        do { body = try payload.get() }
        catch { return .failed(.init(message: error.localizedDescription, attempt: earlier)) }
        let attempt = Attempt(draft: draft, body: body, known: earlier?.known ?? Set(items.map(\.id)))

        do {
            let result = try await api.send("POST", OCScheduleItem.path, body: body)
            let saved = try OCScheduleItem(result["data"], sessionID: sessionID)
            guard saved.name == body["name"].string, saved.raw["action"]["to"]["session"].string == sessionID else {
                throw OCError("Unexpected schedule response.")
            }
            return .saved
        } catch {
            if let message = refusal(error) { return .failed(.init(message: message, attempt: earlier)) }
            do {
                let items = try await OCScheduleItem.read(api, sessionID: sessionID)
                switch attempt.match(in: items) {
                case .missing: return unconfirmed(attempt)
                case .uncertain: return .failed(.init(message: Self.review, attempt: attempt))
                case .found: return .saved
                }
            } catch { return .failed(.init(message: explain(error), attempt: attempt)) }
        }
    }

    private func recover(_ item: OCScheduleItem, attempt: Attempt, seen: OCScheduleItem?) async -> Outcome {
        switch await update(item, seen: seen, submitted: attempt.draft) {
        case .saved: return .saved
        case .failed(var problem):
            problem.attempt = attempt
            return .failed(problem)
        case .changed(let current, _): return .changed(current, attempt: attempt)
        }
    }

    /// `seen` is a newer version the owner was told about.
    func update(_ item: OCScheduleItem, seen: OCScheduleItem?, submitted: OCScheduleDraft? = nil) async -> Outcome {
        let body: OCValue
        do { body = try draft.changes(from: item, onto: seen, submitted: submitted) }
        catch { return .failed(.init(message: error.localizedDescription)) }
        if submitted != nil, body == [:] { return await confirmRecovery(item) }
        let baseline = seen ?? item
        if let outcome = await difference(from: baseline, body: body) { return outcome }
        // The rebased timing can already be on the server.
        if let seen, body == ["trigger": seen.raw["trigger"]] { return .saved }
        do {
            let result = try await api.send("PATCH", OCScheduleItem.path + "/" + OCAPI.segment(item.id), body: body)
            let saved = try OCScheduleItem(result["data"], sessionID: sessionID)
            guard saved.id == item.id, body["name"].string.map({ $0 == saved.name }) ?? true else {
                throw OCError("Unexpected schedule response.")
            }
            return .saved
        } catch {
            if let message = refusal(error) { return .failed(.init(message: message)) }
            return await difference(from: baseline, body: body) ?? unconfirmed(nil)
        }
    }

    private func confirmRecovery(_ item: OCScheduleItem) async -> Outcome {
        // The draft can be back to its original values after a PATCH whose answer was lost.
        do {
            try await OCScheduleAction.confirm(item, api: api, sessionID: sessionID)
            return .saved
        } catch is OCScheduleChanged {
            return .failed(.init(message: Self.review))
        } catch { return .failed(.init(message: explain(error))) }
    }

    /// Nil while the server still has `item`. An earlier save can have arrived after its answer got lost.
    private func difference(from item: OCScheduleItem, body: OCValue) async -> Outcome? {
        do {
            try await OCScheduleAction.confirm(item, api: api, sessionID: sessionID)
            return nil
        } catch let change as OCScheduleChanged {
            return OCScheduleDraft.applied(body, to: change.current) ? .saved : .changed(change.current)
        } catch { return .failed(.init(message: explain(error))) }
    }

    private func unconfirmed(_ attempt: Attempt?) -> Outcome {
        .failed(.init(message: Self.unchanged, attempt: attempt))
    }

    /// OpenCode's own no. Anything else can have reached it.
    private func refusal(_ error: Error) -> String? {
        guard let failure = error as? OCError, let status = failure.status, (400...499).contains(status), status != 408 else { return nil }
        return status == 400 && draft.frequency == .cron
            ? String(localized: "OpenCode couldn’t read this timing. Check the cron expression.") : failure.localizedDescription
    }

    private func explain(_ error: Error) -> String { refusal(error) ?? Self.unreachable }
}

struct OCDiscardQuestion: ViewModifier {
    @Binding var asking: Bool
    let discard: () -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog("Discard your changes?", isPresented: $asking, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive, action: discard)
            Button("Keep editing", role: .cancel) {}
        }
    }
}

#if !os(iOS)
/// Isolated so typing in Name, Prompt, or Cron does not rebuild every time zone row.
private struct OCTimeZonePicker: View {
    @Binding var selection: String

    var body: some View {
        Picker("Time zone", selection: $selection) {
            ForEach(OCTimeZoneList.entries()) {
                Text(verbatim: $0.title).tag($0.id)
            }
        }
    }
}
#endif

/// Every time zone, with the chosen one first.
struct OCTimeZoneList: View {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
    }

    @Binding var selection: String
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    private static var cached: (locale: String, entries: [Entry], titles: [String: String])?

    static func entries(for locale: Locale = .current) -> [Entry] {
        let key = locale.identifier
        if let cached, cached.locale == key { return cached.entries }
        let entries = TimeZone.knownTimeZoneIdentifiers.map { Entry(id: $0, title: format($0, locale: locale)) }
        let titles = Dictionary(entries.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        cached = (key, entries, titles)
        return entries
    }

    static func title(_ id: String) -> String {
        if let cached, cached.locale == Locale.current.identifier, let title = cached.titles[id] { return title }
        return format(id, locale: .current)
    }

    private static func format(_ id: String, locale: Locale) -> String {
        guard let zone = TimeZone(identifier: id) else { return id }
        let city = OCScheduleItem.city(zone)
        guard let name = zone.localizedName(for: .generic, locale: locale), name != city else { return city }
        return city + " (" + name + ")"
    }

    var body: some View {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let zones = Self.entries().filter {
            words.isEmpty ? $0.id != selection
                : $0.title.localizedStandardContains(words) || $0.id.localizedStandardContains(words)
        }
        Form {
            if words.isEmpty, !selection.isEmpty { Section { row(selection, Self.title(selection)) } }
            Section { ForEach(zones) { row($0.id, $0.title) } }
        }
        .ocForm()
        .overlay { if zones.isEmpty { ContentUnavailableView.search(text: words) } }
        .navigationTitle("Time zone")
        .searchable(text: $query, prompt: "City or time zone")
        .ocEscapeGoesBack()
    }

    private func row(_ id: String, _ title: String) -> some View {
        Button {
            selection = id
            dismiss()
        } label: {
            HStack {
                Text(verbatim: title).frame(maxWidth: .infinity, alignment: .leading)
                if id == selection { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(palette.ink)
        .accessibilityAddTraits(id == selection ? .isSelected : [])
    }
}

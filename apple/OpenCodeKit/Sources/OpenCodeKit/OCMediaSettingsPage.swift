import SwiftUI

/// The models that make pictures and videos, for every project or for one.
struct OCMediaSettingsPage: View {
    let api: OCAPI
    let project: String?
    let modelAgents: [OCModelAgent]
    @State private var settings: OCMediaSettings?
    @State private var choices = OCModelSettingsSaveQueue()
    @State private var latestRead: UUID?
    @State private var picking: OCMadeKind?
    @State private var problem: String?
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @Environment(\.duetPalette) private var palette

    private var displayed: OCMediaSettings? { settings.map(choices.mediaSettings(basedOn:)) }
    private var message: String? { choices.mediaMessage ?? problem }
    private var paused: Bool { choices.paused || catalogs?.reloading == true }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Pictures and videos")) {
            if let settings = displayed {
                Group {
                    pictures(settings)
                    videos(settings)
                    OCSettingsGroup(note: String(localized: "Everything made is kept in the project’s Pictures and Videos folders.")) {
                        OCSettingsLine(title: String(localized: "Animated videos"),
                                       note: String(localized: "Agents can also draw and animate a video themselves. That works with any model and doesn’t use a video model."),
                                       indicator: nil)
                    }
                    if settings.differs {
                        OCSettingsGroup {
                            Button { apply(.sameAsMain) } label: {
                                OCSettingsLine(title: String(localized: "Use main Settings"),
                                               note: String(localized: "Removes what is set only here"), indicator: nil)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("settings.media.main")
                        }
                    }
                }
                .disabled(paused)
            } else if message == nil {
                ProgressView("Loading…").frame(maxWidth: .infinity).padding(.vertical, 24)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let message, picking == nil {
                OCSettingsProblem(text: message) { Task { await refresh() } }
                    .padding(.vertical, 8).background(palette.background)
            }
        }
        .toolbar {
            if choices.saving {
                ToolbarItem(placement: .primaryAction) { ProgressView("Saving choices…").controlSize(.small) }
            }
        }
        .task { await load() }
        .onChange(of: choices.completed) { _, _ in
            if choices.failure?.uncertain != true { Task { await load(reportFailure: false) } }
        }
        .ocPage($picking) { kind in
            if let settings = displayed { picker(kind, settings).ocEscapeGoesBack() }
        }
    }

    @ViewBuilder private func pictures(_ settings: OCMediaSettings) -> some View {
        OCSettingsGroup(String(localized: "Pictures"), note: scope(settings)) {
            OCSettingsSwitch(title: String(localized: "Make pictures"), isOn: toggle(settings.isOn(.picture)) { .on(.picture, $0) },
                             id: "settings.media.pictures")
            agents(settings, .picture)
            if settings.isOn(.picture) { modelRow(.picture, settings) }
        }
    }

    @ViewBuilder private func videos(_ settings: OCMediaSettings) -> some View {
        OCSettingsGroup(String(localized: "Videos"),
                        note: String(localized: "Ask for another model or length in a chat and it’s used just that once.")) {
            OCSettingsSwitch(title: String(localized: "Make videos"), isOn: toggle(settings.isOn(.video)) { .on(.video, $0) },
                             id: "settings.media.videos")
            agents(settings, .video)
            if settings.isOn(.video) {
                modelRow(.video, settings)
                if settings.model(.video) != nil { lengthRow(settings) }
                OCSettingsSwitch(title: String(localized: "Ask before each video"),
                                 note: project == nil
                                     ? String(localized: "A video can use a lot of a plan, or cost money. Projects where you chose Always allow don’t ask.")
                                     : String(localized: "A video can use a lot of a plan, or cost money."),
                                 isOn: toggle(settings.asksFirst) { .asks($0) }, id: "settings.media.ask")
            }
            if let actual = self.settings, !choices.reportedMediaGrants(actual).isEmpty {
                Text("OpenCode last reported an Always Allow that still covers videos.")
                    .font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder private func agents(_ settings: OCMediaSettings, _ kind: OCMadeKind) -> some View {
        let names = settings.freerAgents(kind).map { OCModelAgent.displayTitle(for: $0, in: modelAgents) }
        if !names.isEmpty {
            OCSettingsLine(title: String(localized: "Agents with their own rules"), value: names.formatted(.list(type: .and)),
                           warning: String(localized: "What you choose here doesn’t hold them back"), indicator: nil)
        }
    }

    private func scope(_ settings: OCMediaSettings) -> String? {
        guard project != nil else { return nil }
        return settings.differs ? String(localized: "Set for this project only.") : String(localized: "Same as main Settings until you change something here.")
    }

    private func modelRow(_ kind: OCMadeKind, _ settings: OCMediaSettings) -> some View {
        let options = settings.models[kind] ?? []
        let model = settings.model(kind)
        let gone = model.map { model in !options.contains { $0.allows(model) } } ?? false
        return Button { picking = kind } label: {
            OCSettingsLine(title: String(localized: "Model"),
                           value: options.isEmpty && model == nil ? String(localized: "None") : model.map { settings.name($0, kind) } ?? String(localized: "Automatic"),
                           warning: gone ? options.isEmpty ? String(localized: "You aren’t signed in to this model")
                               : String(localized: "You aren’t signed in to this model, so another one is used") : nil)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.media.model." + kind.rawValue)
    }

    private func lengthRow(_ settings: OCMediaSettings) -> some View {
        let lengths = Set(OCMediaSettings.lengths + [settings.seconds].compactMap { $0 }).sorted()
        return Menu {
            Picker("Length", selection: Binding { settings.seconds } set: { apply(.length($0)) }) {
                Text("The model’s own").tag(Int?.none)
                ForEach(lengths, id: \.self) { Text("\($0) seconds").tag(Int?.some($0)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            OCSettingsLine(title: String(localized: "Length"),
                           value: settings.seconds.map { String(localized: "\($0) seconds") } ?? String(localized: "The model’s own"),
                           indicator: "chevron.up.chevron.down")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityIdentifier("settings.media.length")
    }

    private func picker(_ kind: OCMadeKind, _ settings: OCMediaSettings) -> some View {
        VStack(spacing: 0) {
            OCModelChoiceSheet(isPage: true, title: kind == .picture ? String(localized: "Model for pictures") : String(localized: "Model for videos"),
                               models: settings.models[kind] ?? [], selected: settings.model(kind),
                               automaticTitle: String(localized: "Automatic"), profile: api.baseURL.absoluteString + "#" + kind.rawValue,
                               showsDefault: false, supportsEffort: true,
                               savingChoice: choices.saving, choicesPaused: paused, error: message,
                               refresh: { await refresh() }, refreshTitle: "Refresh") { apply(.model(kind, $0)) }
            Text(kind == .picture ? "Only models you’re signed in to are listed."
                 : "Only models you’re signed in to are listed. OpenAI no longer offers a video model, so GPT makes animated videos instead.")
                .font(.footnote).foregroundStyle(palette.muted).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24).padding(.vertical, 10)
                .frame(maxWidth: .infinity)
        }
        .background(palette.background)
    }

    private func toggle(_ value: Bool, _ change: @escaping (Bool) -> OCMediaSettings.Change) -> Binding<Bool> {
        Binding { value } set: { apply(change($0)) }
    }

    private func load(reviewing: Bool = false, reportFailure: Bool = true) async {
        guard !choices.saving else { return }
        let stamp = OCModelSettingsSaveQueue.readStamp()
        let ticket = UUID()
        latestRead = ticket
        do {
            let result = try await OCMediaSettings.read(api, project: project)
            guard !Task.isCancelled, latestRead == ticket else { return }
            let queue = catalogs?.modelSettingsSaves.queue(file: result.file) ?? choices
            queue.didReadMedia(result, since: stamp, reviewing: reviewing)
            choices = queue
            settings = result
            problem = nil
        } catch {
            if reportFailure, !Task.isCancelled, latestRead == ticket { problem = OCServerSelection.explain(error) }
        }
    }

    private func refresh() async {
        guard !choices.saving, catalogs?.reloading != true else { return }
        let client = OCModelClient(api: api)
        if let failure = choices.failure, failure.uncertain {
            await choices.reconcile(using: client)
        } else {
            await load(reviewing: true)
        }
    }

    private func apply(_ change: OCMediaSettings.Change) {
        guard !paused, let settings else { return }
        guard choices.accepts(settings.file) else {
            problem = String(localized: "The settings changed. Refresh and choose again.")
            return
        }
        latestRead = nil
        problem = nil
        let queue = choices
        if queue.enqueue(.media(queue.reviewedMediaEdit(change, in: settings)), reviewed: settings.file) {
            Task { await queue.drain(using: OCModelClient(api: api)) }
        }
    }
}

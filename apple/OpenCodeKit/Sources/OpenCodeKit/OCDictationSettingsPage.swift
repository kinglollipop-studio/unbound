import SwiftUI
#if os(iOS)
import UIKit
#endif

/// One short test recording in Dictation settings, owned by the workspace while it runs.
@MainActor @Observable
final class OCDictationTrial {
    let dictation: OCDictation
    var text = ""

    init(dictation: OCDictation = OCDictation()) { self.dictation = dictation }

    func canToggle(hasChoice: Bool, saving: Bool, workspace: OCWorkspace) -> Bool {
        dictation.busy || (hasChoice && !saving && workspace.canListen)
    }

    func stop() {
        switch dictation.control.phase {
        case .checking, .preparing: dictation.cancel()
        case .recording: dictation.leave()
        case .finishing, .transcribing: dictation.stopTranscribing()
        case .idle: break
        }
    }

    func toggle(choice: OCDictationChoice, workspace: OCWorkspace, scope: OCDictationControl.Scope,
                resolve: @escaping OCDictationControl.Resolve, transcribe: @escaping OCDictationControl.Transcribe) {
        if dictation.busy {
            stop()
            return
        }
        guard workspace.canDictateEditor(dictation) else { return }
        if dictation.control.canRetry { dictation.discardRecording() }
        text = ""
        let words = Binding(get: { [weak self] in self?.text ?? "" }, set: { [weak self] in self?.text = $0 })
        dictation.start(scope: scope, to: .init(text: words, save: { true }, send: nil),
                        resolve: resolve, transcribe: transcribe, choice: choice)
        if dictation.busy { workspace.dictatingEditor(dictation) }
    }

    func background() {
        if dictation.busy { dictation.leave() }
    }

    func cancel() { dictation.cancel() }
    func dismissIssue() { dictation.dismissIssue() }
}

struct OCDictationSettingsPage: View {
    let workspace: OCWorkspace
    let directory: String

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @State private var catalog: OCDictationCatalog?
    @State private var openAIConnected = false
    @State private var connectedProviders: Set<String> = []
    @State private var checking = false
    @State private var saving = false
    @State private var problem: String?
    @State private var showOpenAI = false
    @State private var revision = 0
    @State private var trialState = OCDictationTrial()

    private var api: OCAPI { workspace.api }
    private var store: OCVoiceSettingsStore { workspace.voiceSettings ?? .shared }
    private var client: OCTranscriptionClient { .init(api: api) }
    private var saved: OCDictationChoice? { (try? store.dictation(api: api)) ?? nil }
    private var chosen: OCDictationChoice? {
        if let saved { return saved }
        guard let catalog else { return nil }
        return try? catalog.resolve(nil)
    }
    private var servers: [OCDictationCatalog.Model] {
        catalog?.models.filter { if case .server = $0.choice { return true }; return false } ?? []
    }
    private var cloud: [OCDictationCatalog.Model] {
        catalog?.cloudModels(connectedProviders: connectedProviders, openAIConnected: openAIConnected,
                             chosen: saved) ?? []
    }
    private var actionInk: Color { palette.theme == .unbound ? palette.accent : palette.accentInk }
    private var busy: Bool { saving || trialState.dictation.busy }
    private var catalogRevision: UInt64 { workspace.catalogs.revision(.models, in: directory) }

    private var deviceGroup: String {
        #if os(macOS)
        String(localized: "On this Mac")
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "On this iPad") : String(localized: "On this iPhone")
        #endif
    }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Dictation")) {
            OCSettingsGroup(deviceGroup) {
                choiceRow(.apple, title: "Apple", note: String(localized: "Free, nothing to set up"), id: "settings.dictation.apple")
            }
            OCSettingsGroup(String(localized: "Your server")) {
                if servers.isEmpty {
                    OCSettingsLine(title: checking ? String(localized: "Checking…") : String(localized: "No transcription models"),
                                   indicator: nil)
                }
                ForEach(servers) { model in
                    choiceRow(model.choice, title: model.name, note: String(localized: "Runs on your own computer"),
                              id: "settings.dictation.server.\(model.choice.reference?.key ?? "")")
                }
            }
            OCSettingsGroup(String(localized: "Cloud"),
                            note: String(localized: "Your cloud service receives your recordings and bills you directly.")) {
                if !cloud.contains(where: \.openAI) {
                    Button { showOpenAI = true } label: {
                        OCSettingsLine(title: "OpenAI",
                                       value: openAIConnected ? String(localized: "No transcription model") : String(localized: "Needs an API key"),
                                       indicator: nil)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.dictation.openai")
                    .disabled(busy || !workspace.isOnline)
                }
                ForEach(cloud) { model in
                    choiceRow(model.choice, title: model.openAI ? "OpenAI" : model.name, note: model.openAI ? model.name : nil,
                              id: "settings.dictation.cloud.\(model.choice.reference?.key ?? "")")
                }
                OCPageLink {
                    OCConnectionsPage(workspace: workspace, directory: directory, place: .pushed, claudeAccountCount: nil)
                        .onDisappear { revision += 1 }
                } label: {
                    Text("Add another model").foregroundStyle(actionInk)
                        .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy || !workspace.isOnline)
                .accessibilityIdentifier("settings.dictation.add")
            }
            trial
            if let problem {
                OCSettingsProblem(text: problem, retry: { revision += 1 })
            } else if let saved, saved != .apple, let catalog, (try? catalog.resolve(saved)) == nil {
                OCSettingsProblem(text: String(localized: "Your chosen model isn’t available. Check its connection or choose another model."))
            }
        }
        .task(id: revision) { await read() }
        .onChange(of: catalogRevision) { _, _ in revision += 1 }
        .onChange(of: workspace.isOnline) { _, _ in revision += 1 }
        .ocHoldsLayout(while: showOpenAI)
        .sheet(isPresented: $showOpenAI, onDismiss: { revision += 1 }) {
            OCSignIn(api: api, directory: catalog?.directory ?? directory, integrationID: "openai", serviceName: "OpenAI", keyOnly: true)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { trialState.background() }
        }
        .onDisappear { trialState.cancel() }
    }

    private func choiceRow(_ choice: OCDictationChoice, title: String, note: String?, id: String) -> some View {
        let selected = choice == chosen
        return Button { choose(choice) } label: {
            OCSettingsLine(title: title, note: note, indicator: selected ? "checkmark" : nil, indicatorTint: actionInk)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
        .disabled(busy || !workspace.isOnline)
    }

    private var trial: some View {
        VStack(alignment: .leading, spacing: 10) {
            OCSettingsCard {
                Button { tryIt() } label: {
                    Text(trialTitle)
                        .foregroundStyle(actionInk)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!trialState.canToggle(hasChoice: chosen != nil, saving: saving, workspace: workspace))
                .accessibilityIdentifier("settings.dictation.try")
            }
            if trialState.dictation.busy {
                Text(trialState.dictation.control.phase.status).foregroundStyle(palette.muted).font(.footnote)
                    .padding(.horizontal, 16)
            }
            if !trialState.text.isEmpty {
                Text(verbatim: trialState.text).foregroundStyle(palette.ink).textSelection(.enabled)
                    .accessibilityIdentifier("settings.dictation.transcript")
                    .padding(.horizontal, 16)
            }
            if let issue = trialState.dictation.issue { OCSettingsProblem(text: issue) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trialTitle: LocalizedStringKey {
        switch trialState.dictation.control.phase {
        case .idle: "Try it"
        case .checking, .preparing: "Cancel"
        case .recording, .finishing, .transcribing: "Stop"
        }
    }

    private func tryIt() {
        if trialState.dictation.busy {
            trialState.stop()
            return
        }
        guard let chosen else { return }
        let service = client.dictation(directory: directory, preference: .success(chosen))
        trialState.toggle(choice: chosen, workspace: workspace,
                     scope: .init(server: api.scopeID, directory: directory, context: "try-dictation"),
                     resolve: service.resolve, transcribe: service.transcribe)
    }

    private func choose(_ choice: OCDictationChoice) {
        guard !busy, workspace.isOnline, choice != saved else { return }
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                try await store.saveDictation(choice, api: api)
                trialState.text = ""
                trialState.dismissIssue()
            } catch {
                problem = String(localized: "Couldn’t save your dictation model. Try selecting it again.")
            }
        }
    }

    private func read() async {
        guard workspace.isOnline else {
            catalog = nil
            problem = String(localized: "Reconnect to OpenCode to change your dictation model.")
            return
        }
        checking = true
        defer { if !Task.isCancelled { checking = false } }
        let client = client
        let directory = directory
        async let models = client.dictationCatalog(directory: directory)
        let refresh = store.refresh(api: api)
        do {
            let loaded = try await models
            await refresh?.value
            try Task.checkCancellation()
            catalog = loaded
            problem = nil
            _ = try store.dictation(api: api)
        } catch {
            guard !Task.isCancelled else { return }
            problem = String(localized: "Couldn’t check your dictation models. Try again.")
        }
        let base = catalog?.directory ?? directory
        async let openAI = try? client.hasOpenAIKey(directory: base)
        async let providers = try? OCIntegrationAuth(api: api, directory: base).payPerUseProviders()
        let status = await (openAI, providers)
        if !Task.isCancelled {
            openAIConnected = status.0 == true
            connectedProviders = status.1 ?? []
        }
    }
}

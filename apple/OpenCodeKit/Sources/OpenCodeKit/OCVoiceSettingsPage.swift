import Observation
import SwiftUI

struct OCVoiceOption: Hashable, Identifiable, Sendable {
    static let marin = OCVoiceOption(rawValue: "marin")
    static let all = OCVoiceSettings.commonVoices.map(OCVoiceOption.init(rawValue:))

    let rawValue: String
    var id: String { rawValue }
    var name: String { rawValue.capitalized }
    var previewURL: URL? {
        Bundle.module.url(forResource: rawValue, withExtension: "m4a", subdirectory: "VoiceSamples")
    }

    static func displayName(_ voice: String?) -> String { (voice ?? Self.marin.rawValue).capitalized }

    static var showsWidgetDestination: Bool {
        #if os(iOS)
        OCCompanionFeatures.included
        #else
        true // The Mac can set the preference used by paired iPhone and iPad widgets.
        #endif
    }
}

/// Keep the latest edit visible through a save; one write at a time so an older response can't win.
@MainActor @Observable
final class OCVoiceSettingsEdits {
    struct Draft: Equatable {
        var settings: OCVoiceSettings
        var startIn: OCVoiceShortcutChoice
        var explicitStartIn: OCVoiceShortcutChoice?
    }

    typealias Save = @MainActor (Draft) async throws -> Void
    private(set) var draft: Draft?
    private(set) var saving = false
    private(set) var failed = false
    var invalidStyle: String?
    var loaded = false
    var loadFailed = false
    var hasUnsavedChanges: Bool { draft != nil || invalidStyle != nil }

    @discardableResult func submit(_ draft: Draft, using save: @escaping Save) -> Task<Void, Never>? {
        self.draft = draft
        return retry(using: save)
    }

    @discardableResult func retry(using save: @escaping Save) -> Task<Void, Never>? {
        guard !saving, draft != nil else { return nil }
        saving = true
        failed = false
        return Task {
            defer { saving = false }
            while let next = draft {
                do { try await save(next) }
                catch { failed = true; return }
                if draft == next {
                    draft = nil
                } else if let saved = next.explicitStartIn, draft?.explicitStartIn == saved {
                    // An edit queued during this save doesn't need to set the widget choice again.
                    draft?.explicitStartIn = nil
                }
            }
        }
    }

    func discard() {
        guard !saving else { return }
        draft = nil
        failed = false
        invalidStyle = nil
    }
}

struct OCVoiceSettingsPage: View {
    let workspace: OCWorkspace
    let edits: OCVoiceSettingsEdits
    var reload: () -> Void = {}
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    private var api: OCAPI { workspace.api }
    private var store: OCVoiceSettingsStore { .shared }
    private var canEdit: Bool { workspace.isOnline && edits.loaded }
    private var current: OCVoiceSettingsEdits.Draft {
        edits.draft ?? .init(settings: store.snapshot(api: api),
                            startIn: store.startIn(api: api).flatMap(OCVoiceShortcutChoice.init(rawValue:))
                                ?? OCVoiceShortcutChoice.saved())
    }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Voice")) {
            OCSettingsGroup(String(localized: "Live calls"), note: String(localized: "Changes apply to your next call.")) {
                NavigationLink {
                    OCVoicePicker(
                        selected: Binding(get: { current.settings.liveVoice ?? OCVoiceOption.marin.rawValue },
                                          set: { voice in update { $0.settings.voice = voice } }),
                        canChoose: { canEdit },
                        status: { status }
                    )
                } label: {
                    OCSettingsLine(title: String(localized: "Voice"),
                                   value: OCVoiceOption.displayName(current.settings.liveVoice))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.voice.choose")

                segment("Talking speed", note: "Speed is exact on Apple Watch. It may vary on other devices.",
                        selection: choice(\.settings.speed),
                        options: [(.slower, "Slower"), (.normal, "Normal"), (.faster, "Faster")])
                    .accessibilityIdentifier("settings.voice.speed")

                segment("Reply timing", note: "How soon Unbound replies when you pause.",
                        selection: choice(\.settings.replyTiming),
                        options: [(.patient, "Patient"), (.normal, "Normal"), (.quick, "Quick")])
                    .accessibilityIdentifier("settings.voice.timing")

                style

                OCSettingsSwitch(title: String(localized: "Call feedback"),
                                 note: String(localized: "Quiet sounds and taps during calls."),
                                 isOn: choice(\.settings.callFeedback), id: "settings.voice.feedback")
                    .disabled(!canEdit)
            }
            if OCVoiceOption.showsWidgetDestination {
                OCSettingsGroup(String(localized: "Widgets"),
                                note: String(localized: "Applies to Home Screen and Lock Screen widgets.")) {
                    Menu {
                        Picker("Start voice in", selection: Binding(get: { current.startIn }, set: { startIn in
                            update { $0.startIn = startIn; $0.explicitStartIn = startIn }
                        })) {
                            Text("Everything").tag(OCVoiceShortcutChoice.everything)
                            Text("Last used for voice").tag(OCVoiceShortcutChoice.lastVoice)
                        }
                        .pickerStyle(.inline).labelsHidden()
                    } label: {
                        OCSettingsLine(title: String(localized: "Start voice in"),
                                       value: current.startIn == .everything ? String(localized: "Everything")
                                           : String(localized: "Last used for voice"),
                                       indicator: "chevron.up.chevron.down")
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    .accessibilityIdentifier("settings.voiceWidgetDestination")
                    .disabled(!canEdit)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { status }
    }

    @ViewBuilder private var status: some View {
        if !canEdit || edits.failed || edits.saving {
            VStack(alignment: .leading, spacing: 8) {
                if !workspace.isOnline {
                    OCSettingsProblem(text: String(localized: "Reconnect to OpenCode to change voice settings."))
                } else if !edits.loaded {
                    if edits.loadFailed {
                        OCSettingsProblem(text: String(localized: "Couldn’t load voice settings."),
                                          retry: { reload() })
                    } else {
                        ProgressView("Loading…").padding(.horizontal, 16)
                    }
                }
                if edits.failed {
                    OCSettingsProblem(text: String(localized: "Couldn’t save voice settings."),
                                      retry: canEdit ? { edits.retry(using: save) } : nil)
                } else if edits.saving {
                    ProgressView("Saving…").padding(.horizontal, 16)
                }
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.background)
        }
    }

    private func segment<Value: Hashable>(_ title: LocalizedStringKey, note: LocalizedStringKey, selection: Binding<Value>,
                                           options: [(Value, LocalizedStringKey)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).accessibilityHidden(true)
            let picker = Picker(title, selection: selection) {
                ForEach(options.indices, id: \.self) { i in Text(options[i].1).tag(options[i].0) }
            }
            .labelsHidden()
            .tint(palette.accentInk)
            .disabled(!canEdit)
            if typeSize.isAccessibilitySize {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented)
            }
            Text(note).font(.footnote).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    private var style: some View {
        let limit = OCVoiceSettings.maxStyleBytes
        return VStack(alignment: .leading, spacing: 8) {
            Text("Style").accessibilityHidden(true)
            TextField("Style", text: Binding {
                edits.invalidStyle ?? current.settings.style
            } set: { text in
                guard canEdit else { return }
                guard text.utf8.count <= limit else { edits.invalidStyle = text; return }
                edits.invalidStyle = nil
                update { $0.settings.style = text }
            }, prompt: Text("Be brief and a little dry.").foregroundStyle(palette.muted), axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.plain)
                .foregroundStyle(palette.ink)
                .frame(minHeight: 52, alignment: .topLeading)
                .accessibilityIdentifier("settings.voice.style")
                .disabled(!canEdit)
            if edits.invalidStyle != nil {
                Text("Style is too long. Shorten it to save.")
                    .font(.footnote).foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: edits.invalidStyle != nil) { _, invalid in
            if invalid { AccessibilityNotification.Announcement(String(localized: "Style is too long. Shorten it to save.")).post() }
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    private func choice<Value>(_ key: WritableKeyPath<OCVoiceSettingsEdits.Draft, Value>) -> Binding<Value> {
        Binding { current[keyPath: key] } set: { value in update { $0[keyPath: key] = value } }
    }

    private func update(_ change: (inout OCVoiceSettingsEdits.Draft) -> Void) {
        guard canEdit else { return }
        let old = current
        var next = old
        change(&next)
        guard next != old else { return }
        edits.submit(next, using: save)
    }

    private func save(_ draft: OCVoiceSettingsEdits.Draft) async throws {
        try await store.save(draft.settings, api: api, startIn: draft.explicitStartIn?.rawValue)
    }
}

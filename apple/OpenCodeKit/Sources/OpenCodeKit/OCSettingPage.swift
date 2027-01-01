import SwiftUI

/// Where a value sits inside a setting.
struct OCSettingPlace: Equatable {
    /// Every name on the way, the setting's own first.
    let path: [String]
    /// The nearest names that OpenCode itself defines. An owner's own names say nothing about what a value is.
    let name: String
    let parent: String?
    var title: String

    init(key: String) {
        path = [key]
        name = key
        parent = nil
        title = OCSettingIndex.label(key).1
    }

    private init(path: [String], name: String, parent: String?, title: String) {
        self.path = path
        self.name = name
        self.parent = parent
        self.title = title
    }

    func field(_ field: String) -> Self {
        Self(path: path + [field], name: field, parent: name, title: OCSettingWords.title(field, in: name))
    }

    /// An entry keeps the name of its list, which is what says what it is.
    func entry(_ id: String, title: String? = nil) -> Self {
        Self(path: path + [id], name: name, parent: parent, title: title ?? id)
    }
}

/// One setting with a control for everything in it.
struct OCSettingPage: View {
    let api: OCAPI
    let project: String?
    let edit: OCSettingsEdit
    var main: OCSettingsEdit?
    let schema: OCSettingsSchema
    let onSave: (OCFile, String?) -> Void

    // The page that opens this one holds plain values only, so the two never redraw each other.
    var body: some View {
        OCSettingForm(api: api, project: project, edit: edit, main: main, schema: schema, onSave: onSave)
    }
}

private struct OCSettingForm: View {
    @State private var draft: OCSettingDraft
    @Environment(\.duetPalette) private var palette

    init(api: OCAPI, project: String?, edit: OCSettingsEdit, main: OCSettingsEdit?, schema: OCSettingsSchema,
         onSave: @escaping (OCFile, String?) -> Void) {
        _draft = State(initialValue: OCSettingDraft(api: api, project: project, edit: edit, main: main, schema: schema, onSave: onSave))
    }

    var body: some View {
        let place = OCSettingPlace(key: draft.key)
        OCSettingScreen(draft: draft, title: place.title, changed: draft.changed) {
            VStack(alignment: .leading, spacing: 20) {
                if let summary = OCSettingIndex.summary(draft.key) {
                    Text(verbatim: summary).font(.subheadline).foregroundStyle(palette.muted).padding(.horizontal, 16)
                }
                if draft.readOnly {
                    Label("OpenCode looks after this one.", systemImage: "lock").foregroundStyle(palette.muted).padding(.horizontal, 16)
                }
                Group {
                    if draft.key == "experimental" { OCExperimentPage(values: $draft.value) }
                    else {
                        OCSettingContent(place: place, schema: draft.definition, inherited: draft.inherited, value: $draft.value)
                    }
                }
                .disabled(draft.readOnly)
                if !draft.readOnly, draft.canReset {
                    OCSettingsGroup(note: draft.project == nil ? nil : adds) {
                        Button(role: .destructive, action: draft.reset) {
                            OCSettingsLine(title: resetTitle, indicator: nil, destructive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("native-setting.reset")
                    }
                }
            }
        } save: { await draft.save() } discard: { draft.forget(below: []) }
        .task { await draft.readChoices() }
    }

    private var resetTitle: String {
        if draft.key == "experimental" { return String(localized: "Reset editable experiments") }
        return draft.project == nil ? String(localized: "Use default") : String(localized: "Use main setting")
    }

    /// OpenCode adds these to the main ones instead of replacing them.
    private var adds: String? {
        ["instructions", "skills"].contains(draft.key) ? String(localized: "The ones in main Settings still count here.") : nil
    }
}

/// The frame around a setting, or around one entry of it.
struct OCSettingScreen<Content: View>: View {
    let draft: OCSettingDraft
    let title: String
    let changed: Bool
    @ViewBuilder let content: Content
    let save: () async -> Bool
    let discard: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let issue = draft.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
                        .font(.callout).padding(.horizontal, 16).accessibilityIdentifier("native-setting.issue")
                }
                content.disabled(draft.busy)
                if changed, let problem = draft.problem {
                    Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(palette.muted)
                        .font(.callout).padding(.horizontal, 16).accessibilityIdentifier("native-setting.problem")
                }
            }
            .ocSettingsColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.background)
        .foregroundStyle(palette.ink)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !draft.readOnly {
                ToolbarItem(placement: .confirmationAction) {
                    Button(draft.busy ? "Saving…" : "Save") { Task { if await save() { dismiss() } } }
                        .disabled(!changed || draft.problem != nil || draft.conflict || draft.busy)
                        .accessibilityIdentifier("native-setting.save")
                }
            }
        }
        .ocEditingPage(changed: changed, busy: draft.busy, discard: discard)
        .environment(draft)
    }
}

/// One entry of a list on a page of its own. Saving it saves the setting.
struct OCSettingEntryPage: View {
    let draft: OCSettingDraft
    let place: OCSettingPlace
    let schema: OCValue
    let inherited: OCValue?
    @Binding var value: OCValue?
    /// It was only just added, so leaving without saving takes it away again.
    let isNew: Bool
    @State private var start: OCValue?
    @State private var seen: Int?
    @State private var removing = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    private var changed: Bool { seen != nil && (value != start || draft.changed && draft.problem != nil) }
    private var copies: Bool { draft.shows(inherited, for: schema, value: value) }

    var body: some View {
        OCSettingScreen(draft: draft, title: place.title, changed: changed) {
            VStack(alignment: .leading, spacing: 20) {
                OCSettingContent(place: place, schema: schema, inherited: inherited,
                                 value: draft.shown($value, inherited: inherited, schema: schema), isEntry: true)
                if copies {
                    Text(hasHidden ? "From main Settings. If you change it here, this project gets its own copy, and hidden keys have to be entered again."
                         : "From main Settings. If you change it here, this project gets its own copy.")
                        .font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 16)
                }
                if value != nil, !isNew {
                    OCSettingsGroup {
                        Button(role: .destructive) { if inherited == nil { removing = true } else { value = nil } } label: {
                            OCSettingsLine(title: inherited == nil ? String(localized: "Remove \(place.title)")
                                           : String(localized: "Use main setting"), indicator: nil, destructive: true)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("native-setting.entry.reset")
                    }
                }
            }
        } save: { await draft.save() } discard: {
            draft.forget(below: place.path)
            value = start
        }
        .onAppear {
            if seen == nil { start = isNew ? nil : value }
            else if seen != draft.revision { start = value }
            seen = draft.revision
        }
        .confirmationDialog("Remove \(place.title)?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Self.confirmRemoval(in: draft, at: place.path, value: $value) { dismiss() }
            }
        }
    }

    static func confirmRemoval(in draft: OCSettingDraft, at path: [String], value: Binding<OCValue?>, dismiss: () -> Void) {
        draft.forget(below: path)
        value.wrappedValue = nil
        dismiss()
    }

    private var hasHidden: Bool {
        func hides(_ value: OCValue) -> Bool { value == .null || value.object.values.contains(where: hides) }
        return inherited.map(hides) ?? false
    }
}

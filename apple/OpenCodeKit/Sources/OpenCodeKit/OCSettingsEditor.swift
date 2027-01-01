import Foundation
import SwiftUI

struct OCSettingsEditor: View {
    let api: OCAPI
    let project: String?
    var initialQuery = ""

    var body: some View {
        OCSettingsDirectory(api: api, project: project, initialQuery: initialQuery)
            .id(Scope(server: api.scopeID, project: project, query: initialQuery))
    }

    private struct Scope: Hashable {
        let server: UUID
        let project: String?
        let query: String
    }
}

private struct OCSettingsDirectory: View {
    @Environment(\.duetPalette) private var palette
    @State private var files: OCSettingFiles
    @State private var query: String
    @State private var searchIndex: OCSettingIndex.SearchIndex?
    @State private var selection: OCSettingSelection?
    @State private var refresh = 0

    init(api: OCAPI, project: String?, initialQuery: String) {
        _files = State(initialValue: OCSettingFiles(api: api, project: project, readsMain: false))
        _query = State(initialValue: initialQuery)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let schema = OCSettingsSchema.bundled {
                    if let issue = files.issue { OCSettingsProblem(text: issue) { reload() } }
                    if let issue = files.saveIssue { OCSettingsProblem(text: issue) }
                    if let issue = files.timeZoneIssue {
                        if let zone = files.fields["timezone"]?.string {
                            OCSettingsProblem(text: issue) { files.set("timezone", to: .string(zone)) }
                                .disabled(!files.canEdit || !files.pending.isEmpty)
                        } else {
                            OCSettingsProblem(text: issue)
                        }
                    }
                    if let file = files.file {
                        source(file)
                        catalog(schema: schema)
                    } else if files.issue == nil {
                        ProgressView("Loading settings…").frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                } else {
                    Text("Unbound couldn’t load the list of settings.").foregroundStyle(palette.warn)
                }
            }
            .ocSettingsColumn()
        }
        .background(palette.background)
        .navigationTitle("Edit as text")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .ocPage($selection, onClose: { reload() }) { selection in
            if let schema = OCSettingsSchema.bundled {
                OCSettingEditPage(api: files.api, project: files.project, edit: selection.edit, schema: schema) { saved, issue in
                    files.didSave(saved, key: selection.edit.key, issue: issue)
                }
            }
        }
        .task(id: refresh) { await files.load() }
        .task {
            let index = await OCSettingIndex.bundledSearchIndex.value
            if !Task.isCancelled { searchIndex = index }
        }
    }

    private func reload() {
        files.invalidate()
        refresh += 1
    }

    private func source(_ file: OCFile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: file.name).font(.headline).foregroundStyle(palette.ink)
            Text(files.project == nil ? "Everything OpenCode can read from this server’s settings file."
                 : "What you set here applies to this project alone. The rest comes from the server.")
                .font(.subheadline).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
            if file.original == nil {
                Text("There is no file yet. Saving a setting creates it.")
                    .font(.subheadline).foregroundStyle(palette.muted)
            }
        }
        .padding(.horizontal, 16)
    }

    private func catalog(schema: OCSettingsSchema) -> some View {
        let keys = searchIndex?.keys(matching: query) ?? Set(schema.properties.keys.filter {
            OCSettingIndex.matches(query, key: $0, field: nil)
        })
        // The schema reference is metadata. The updater only uses the server file.
        let groups = OCSettingIndex.groups(keys: keys.subtracting(files.project == nil ? ["$schema"] : ["$schema", "update"]))
        return VStack(alignment: .leading, spacing: 20) {
            OCSettingsSearchField(prompt: "Search settings", query: $query, id: "native-settings.search")
            if groups.isEmpty {
                if searchIndex == nil {
                    ProgressView("Searching…").frame(maxWidth: .infinity)
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
            ForEach(groups, id: \.title) { group in
                OCSettingsGroup(group.title) {
                    ForEach(group.keys, id: \.self) { key in
                        Button { selection = files.open(key) } label: { row(key, schema: schema) }
                        .buttonStyle(.plain)
                        .disabled(!files.canEdit)
                        .accessibilityIdentifier("native-settings.text.\(key)")
                    }
                }
            }
        }
    }

    private func row(_ key: String, schema: OCSettingsSchema) -> some View {
        OCSettingsLine(title: OCSettingIndex.label(key).1,
                       note: OCSettingIndex.summary(key) ?? schema.properties[key]?["description"].string,
                       value: files.fields[key] == nil ? nil : String(localized: "Set here"))
    }
}

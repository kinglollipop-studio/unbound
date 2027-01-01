import SwiftUI

/// The server's own options, in plain words.
struct OCServerSettings: View {
    let api: OCAPI
    var initialQuery = ""
    /// The active folder is only used to look up the Artifacts plugin’s status.
    var directory = ""
    var serverName: String?
    /// Main Settings may open one native key instead of reopening a broad query.
    var initialKey: String?

    var body: some View {
        OCSettingOptions(api: api, project: nil, query: initialQuery, serverName: serverName,
                         directory: directory, initialKey: initialKey)
    }
}

/// Every option OpenCode has, for the server or for one project, each with a control that fits it.
struct OCSettingOptions: View {
    let api: OCAPI
    let project: String?
    var query = ""
    var projectName: String?
    var serverName: String?
    var directory = ""
    var initialKey: String?
    var projectSections: ProjectSections?

    struct ProjectSections {
        let chatActions: AnyView
        let copyFolder: AnyView
    }

    var body: some View {
        OCSettingOptionsList(api: api, project: project, query: query, projectName: projectName,
                             serverName: serverName, directory: directory, initialKey: initialKey,
                             projectSections: projectSections)
            .id(Scope(server: api.scopeID, project: project, query: query, initialKey: initialKey))
    }

    private struct Scope: Hashable {
        let server: UUID
        let project: String?
        let query: String
        let initialKey: String?
    }

    /// The common options, before the rest of the file.
    static func groups(project: Bool) -> [OCSettingIndex.Group] {
        project ? [
            .init(title: String(localized: "Chats"), keys: ["snapshots", "share", "tool_output", "compaction", "warming", "media"]),
            .init(title: String(localized: "Files and code"), keys: ["formatter", "lsp", "watcher", "worktree", "shell", "references"]),
            .init(title: String(localized: "Tools"), keys: ["mcp", "commands", "skills", "websearch", "plugins"])
        ] : [
            .init(title: String(localized: "Chats"), keys: ["compaction", "warming", "tool_output", "media"]),
            .init(title: String(localized: "Files"), keys: ["snapshots"]),
            .init(title: String(localized: "Code"), keys: ["formatter", "lsp", "watcher", "worktree"])
        ]
    }

    /// Everything else. What has a page of its own, or does nothing in a project's file, isn't repeated.
    static let dedicatedKeys: Set<String> = ["model", "default_agent", "permissions", "$schema"]

    static func others(project: Bool, all: Set<String>) -> Set<String> {
        let shown = Set(groups(project: project).flatMap(\.keys))
        let elsewhere: Set<String> = project ? ["model", "default_agent", "permissions", "update", "$schema"] : [
            "$schema", "model", "default_agent", "permissions", "update", "timezone", "share",
            "websearch", "mcp", "commands", "instructions"
        ]
        return all.subtracting(shown).subtracting(elsewhere)
    }

    static func advancedKeys(_ keys: Set<String>) -> [String] {
        let ordered = ["agents", "providers", "identities", "skills", "plugins", "automations", "policies",
                       "enterprise", "shell", "references", "username", "experimental", "snapshots", "share",
                       "tool_output", "compaction", "warming", "media", "formatter", "lsp", "watcher", "worktree",
                       "mcp", "commands", "websearch", "instructions", "timezone"]
        return ordered.filter(keys.contains) + keys.subtracting(ordered).sorted()
    }

    /// Search finds what has a page of its own too, except where it does nothing.
    static func offered(project: Bool, all: Set<String>) -> Set<String> {
        project ? others(project: true, all: all).union(groups(project: true).flatMap(\.keys)) : all.subtracting(dedicatedKeys)
    }
}

/// The settings files behind the options, shared by the pages that show them.
@MainActor @Observable
final class OCSettingFiles {
    let api: OCAPI
    let project: String?
    private let readsMain: Bool
    private(set) var file: OCFile?
    private(set) var main: OCFile?
    private(set) var fields: [String: OCValue] = [:]
    private(set) var mainFields: [String: OCValue] = [:]
    private(set) var issue: String?
    private var needsRefresh = true
    @ObservationIgnored private var readID = UUID()

    init(api: OCAPI, project: String?, readsMain: Bool = true) {
        self.api = api
        self.project = project
        self.readsMain = readsMain
    }

    var canEdit: Bool { file != nil && !needsRefresh }

    func invalidate() {
        needsRefresh = true
        readID = UUID()
    }

    func refresh() {
        invalidate()
        Task { await load() }
    }

    func revision(in catalogs: OCCatalogChanges?) -> UInt64? {
        catalogs?.revision(.options, in: project ?? file?.directory ?? "", including: main?.directory)
    }

    func load() async {
        guard !Task.isCancelled else { return }
        invalidate()
        let ticket = readID
        do {
            let config = OCGlobalConfig(api: api)
            let own = try await config.file(project: project)
            let shared: OCFile? = readsMain && project != nil ? try await config.file() : nil
            let inherited = try shared?.document.value.object ?? [:]
            try Task.checkCancellation()
            guard readID == ticket else { return }
            try adopt(own)
            main = shared
            mainFields = inherited
        } catch {
            guard !Task.isCancelled, readID == ticket else { return }
            let reason = OCServerSelection.explain(error)
            issue = file == nil ? reason : String(localized: "Showing older settings. \(reason)")
        }
    }

    func adopt(_ source: OCFile) throws {
        fields = try source.document.value.object
        file = source
        needsRefresh = false
        issue = nil
        readID = UUID()
    }

    func value(_ key: String) -> String {
        OCSettingIndex.value(key, OCSettingIndex.together(key, own: fields[key], main: mainFields[key]))
    }

    /// The setting being saved, shown as it was chosen until the server answers.
    private(set) var pending: [String: OCValue] = [:]
    private(set) var saveIssue: String?
    private(set) var timeZoneIssue: String?

    /// Changes one value at once, without opening the setting.
    @discardableResult
    func set(_ key: String, to value: OCValue, home: OCSession? = nil) -> Task<Bool, Never> {
        guard canEdit, pending.isEmpty, let file, let schema = OCSettingsSchema.bundled else { return Task { false } }
        pending[key] = value
        saveIssue = nil
        return Task {
            defer { pending = [:] }
            if key == "timezone", project == nil {
                let result = await OCServerPage.saveTimeZone(value.string, api: api, home: home) {
                    await write(key, value: value, file: file, schema: schema)
                }
                if result.saved { timeZoneIssue = result.issue }
                else if let issue = result.issue { saveIssue = issue }
                return result.saved
            }
            return await write(key, value: value, file: file, schema: schema)
        }
    }

    private func write(_ key: String, value: OCValue, file: OCFile, schema: OCSettingsSchema) async -> Bool {
        do {
            let edit = try OCSettingsEdit(file: file, key: key)
            if let bytes = try edit.updatedBytes(value, schema: schema, from: .controls) {
                try adopt(await edit.save(bytes, api: api, project: project))
            } else if key == "timezone", project == nil {
                // Check that the zone still matches the server before retrying the Proactive update.
                let current = try await OCGlobalConfig(api: api).file()
                guard current == file else { throw OCError("The file changed on the host.", status: 409) }
            }
            return true
        } catch {
            let moved = (error as? OCError)?.status == 409
            await load()
            saveIssue = moved ? String(localized: "Another change was saved first. Check the settings and try again.")
                : String(localized: "OpenCode couldn’t confirm the change.")
            return false
        }
    }

    func didSave(_ source: OCFile, key: String, issue: String?) {
        try? adopt(source)
        if key == "timezone", project == nil {
            saveIssue = nil
            timeZoneIssue = issue
        }
    }

    /// Whether a setting that can be on or off is on.
    func isOn(_ key: String) -> Bool {
        let value = pending[key] ?? OCSettingIndex.together(key, own: fields[key], main: mainFields[key])
        return OCSettingIndex.isOn(key, value)
    }

    /// Turns a setting on or off and keeps everything else it says.
    func turn(_ key: String, on: Bool) {
        if case .object(var map) = fields[key], key == "compaction" {
            map["auto"] = .bool(on)
            set(key, to: .object(map))
        } else {
            set(key, to: key == "compaction" ? ["auto": .bool(on)] : .bool(on))
        }
    }

    func open(_ key: String) -> OCSettingSelection? {
        guard canEdit, let file, let edit = try? OCSettingsEdit(file: file, key: key) else { return nil }
        return .init(edit: edit, main: main.flatMap { try? OCSettingsEdit(file: $0, key: key) })
    }
}

struct OCSettingSelection: Identifiable {
    let id = UUID()
    let edit: OCSettingsEdit
    let main: OCSettingsEdit?
}

private struct OCSettingOptionsList: View {
    let projectName: String?
    let serverName: String?
    let directory: String
    let projectSections: OCSettingOptions.ProjectSections?
    @State private var files: OCSettingFiles
    @State private var plugins = OCPluginCatalogState()
    @State private var query: String
    @State private var selectedKey: String?
    @State private var index: OCSettingIndex.SearchIndex?
    @State private var selection: OCSettingSelection?
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    init(api: OCAPI, project: String?, query: String, projectName: String?, serverName: String?, directory: String,
         initialKey: String?, projectSections: OCSettingOptions.ProjectSections?) {
        self.projectName = projectName
        self.serverName = serverName
        self.directory = directory
        self.projectSections = projectSections
        _files = State(initialValue: OCSettingFiles(api: api, project: project))
        _selectedKey = State(initialValue: initialKey)
        _query = State(initialValue: initialKey.map { OCSettingIndex.label($0).1 } ?? query)
    }

    private var project: Bool { files.project != nil }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var searchField: Binding<String> {
        Binding { query } set: { query = $0; selectedKey = nil }
    }

    private var projectHeading: String {
        guard let name = projectName ?? files.project.map({ ($0 as NSString).lastPathComponent }), !name.isEmpty else {
            return String(localized: "Project options")
        }
        return String(localized: "\(name) · Project options")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if search.isEmpty, let projectSections { projectSections.chatActions }
                OCSettingsSearchField(prompt: project ? String(localized: "Search options") : String(localized: "Search"), query: searchField, id: "native-settings.search")
                if !project {
                    let scope = serverName.map { String(localized: "All projects on \($0)") } ?? String(localized: "All projects on this server")
                    Text(verbatim: scope).font(.subheadline).foregroundStyle(palette.muted).padding(.horizontal, 16)
                }
                if let issue = files.issue { OCSettingsProblem(text: issue) { files.refresh() } }
                if let issue = files.saveIssue { OCSettingsProblem(text: issue) }
                if let issue = files.timeZoneIssue {
                    if let zone = files.fields["timezone"]?.string {
                        OCSettingsProblem(text: issue) { files.set("timezone", to: .string(zone)) }
                            .disabled(!files.canEdit || !files.pending.isEmpty)
                    } else {
                        OCSettingsProblem(text: issue)
                    }
                }
                if files.file == nil && files.issue == nil {
                    ProgressView("Loading settings…").frame(maxWidth: .infinity).padding(.vertical, 24)
                }
                if let schema = OCSettingsSchema.bundled, files.file != nil || !project {
                    if search.isEmpty { everyday(schema) } else { found(schema) }
                } else if search.isEmpty, let projectSections {
                    projectSections.copyFolder
                }
            }
            .ocSettingsColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.background)
        .navigationTitle(project && projectSections == nil ? "Project options" : "Advanced")
        .ocProjectDoneToolbar(disabled: !files.pending.isEmpty)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        // An open setting keeps the file it started from.
        .task(id: OCCatalogRead(scope: phase == .active, revision: files.revision(in: catalogs))) {
            if phase == .active, selection == nil { await files.load() }
        }
        // Edit as text may have changed the file.
        .onAppear { if files.file != nil, selection == nil { files.refresh() } }
        .task {
            let found = await OCSettingIndex.bundledSearchIndex.value
            if !Task.isCancelled { index = found }
        }
        .ocSettingPages($selection, files: files, onClose: { files.refresh() })
    }

    @ViewBuilder private func everyday(_ schema: OCSettingsSchema) -> some View {
        let all = Set(schema.properties.keys)
        let other = OCSettingOptions.others(project: project, all: all)
        if project {
            projectRows(keys: OCSettingOptions.offered(project: true, all: all))
        } else {
            serverChatsFilesAndCode(keys: all, includeArtifactHistory: true, inline: true)
            let group = OCSettingIndex.Group(title: String(localized: "Server options"), keys: OCSettingOptions.advancedKeys(other))
            OCSettingOptionRows(group: group, files: files, selection: $selection)
        }
        if let projectSections { projectSections.copyFolder }
        editAsText
    }

    private var editAsText: some View {
        OCSettingsGroup {
            NavigationLink { OCSettingsEditor(api: files.api, project: files.project).ocEscapeGoesBack() } label: {
                OCSettingsLine(title: String(localized: "Edit as text"), note: String(localized: "For values without a control"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("native-settings.all")
        }
    }

    @ViewBuilder private func found(_ schema: OCSettingsSchema) -> some View {
        let all = Set(schema.properties.keys)
        let offered = OCSettingOptions.offered(project: project, all: all)
        let matches = selectedKey.map { Set([$0]) } ?? index?.keys(matching: search)
            ?? all.filter { OCSettingIndex.matches(search, key: $0, field: nil) }
        let keys = matches.intersection(offered)
        let artifact = OCSettingIndex.artifactHistoryKey
        let includeArtifactHistory = !project && OCPlugin.unbound("artifacts") != nil
            && (selectedKey.map { $0 == artifact } ?? OCSettingIndex.matches(search, key: artifact, field: nil))
        if keys.isEmpty && !includeArtifactHistory { ContentUnavailableView.search(text: search) }
        if project {
            if !keys.isEmpty { projectRows(keys: keys) }
        } else {
            let moved = Set(OCSettingOptions.groups(project: false).flatMap(\.keys))
            serverChatsFilesAndCode(keys: keys, includeArtifactHistory: includeArtifactHistory, inline: false)
            ForEach(OCSettingIndex.groups(keys: keys.subtracting(moved)), id: \.title) {
                OCSettingOptionRows(group: $0, files: files, selection: $selection)
            }
        }
    }

    private func projectRows(keys: Set<String>) -> some View {
        OCSettingOptionRows(group: .init(title: projectHeading, keys: OCSettingOptions.advancedKeys(keys)),
                            files: files, selection: $selection)
    }

    private func serverChatsFilesAndCode(keys: Set<String>, includeArtifactHistory: Bool, inline: Bool) -> some View {
        let switches: Set<String> = ["compaction", "warming", "snapshots", "formatter", "lsp"]
        return ForEach(OCSettingOptions.groups(project: false), id: \.title) { group in
            let found = group.keys.filter(keys.contains)
            let plugin = includeArtifactHistory && group.keys.contains("snapshots") ? OCPlugin.unbound("artifacts") : nil
            if !found.isEmpty || plugin != nil {
                OCSettingsGroup(group.title) {
                    ForEach(found, id: \.self) { key in
                        let note = OCSettingIndex.summary(key)
                        if inline && switches.contains(key) {
                            OCSettingFileSwitch(key: key, note: note, files: files, selection: $selection)
                        } else {
                            OCSettingFileRow(key: key, note: note, value: key == "media" ? pictureSize : nil,
                                             files: files, selection: $selection)
                        }
                    }
                    if let plugin {
                        let key = OCSettingIndex.artifactHistoryKey
                        OCPluginRow(plugin: plugin, title: OCSettingIndex.label(key).1, note: OCSettingIndex.summary(key),
                                    api: files.api, directory: directory, state: plugins)
                    }
                }
            }
        }
    }

    private var pictureSize: String {
        files.fields["media"]?["image"]["auto_resize"] == false ? String(localized: "Full size") : String(localized: "Made smaller")
    }
}

struct OCSettingOptionRows: View {
    let group: OCSettingIndex.Group
    let files: OCSettingFiles
    @Binding var selection: OCSettingSelection?
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCSettingsGroup(group.title) {
            ForEach(group.keys, id: \.self) { key in
                let own = files.project != nil && files.fields[key] != nil
                Button { selection = files.open(key) } label: { line(key, own: own) }
                .buttonStyle(.plain)
                .disabled(!files.canEdit)
                .accessibilityIdentifier("native-settings.key.\(key)")
            }
        }
    }

    private func line(_ key: String, own: Bool) -> some View {
        let value = files.file == nil ? nil : files.value(key)
        let origin: String? = files.project == nil ? nil : own ? String(localized: "Set here")
            : files.mainFields[key] != nil ? String(localized: "Main setting") : String(localized: "OpenCode default")
        return OCSettingsLine(title: OCSettingIndex.label(key).1, note: OCSettingIndex.summary(key),
                              value: value.map { current in origin.map { String(localized: "\($0) · \(current)") } ?? current },
                              dot: own ? palette.accent : nil)
    }
}

extension View {
    func ocSettingPages(_ selection: Binding<OCSettingSelection?>, files: OCSettingFiles,
                        onClose: @escaping () -> Void = {}) -> some View {
        ocPage(selection, onClose: onClose) { selection in
            if let schema = OCSettingsSchema.bundled {
                OCSettingPage(api: files.api, project: files.project, edit: selection.edit, main: selection.main, schema: schema) { saved, issue in
                    files.didSave(saved, key: selection.edit.key, issue: issue)
                }
            }
        }
    }
}
